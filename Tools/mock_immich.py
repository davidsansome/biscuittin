#!/usr/bin/env python3
"""Minimal mock Immich server for verifying Biscuit Tin end to end.

Mirrors a real v3.1.0 server's conventions where they have been checked: the
public server/ping|version|features|config endpoints, `.well-known/immich`,
server/about requiring auth, login rejecting a wrong password with 401, and
API keys in `x-api-key`. Assets are synthetic, with solid-colour PNG thumbnails
so remote tiles are visually distinguishable from local ones. `sync/stream`
sends them as `AssetV2`/`AssetExifV1` lines until acked, keeping one checkpoint
per ack prefix as the real server does; `reset: true` clears the checkpoints.
As on a real server, sync refuses API keys. `--sync-reset` starts the session with a
pending sync reset, as a server does once a session's checkpoint is older than its
30-day audit retention: every non-reset stream is answered with a lone `SyncResetV1`
line until a `reset: true` stream, or an ack of that line, clears it and the
checkpoints (v3.2.4's `SyncService`).

Partner sharing is modelled too: a partner ("Alice") shares a library with the
signed-in user, and the user shares with someone else ("Bob"), so the app must
tell the two directions apart. `--partners N` changes how many partners share
with the user (0 hides the feature).

`/video/playback` serves a real H.264 clip for the synthetic video, honouring
HTTP range requests the way AVPlayer issues them.
Live Photos follow the real server (v3.1.0 and v4.0.1 sources): the video is a `hidden`
asset the still names in `livePhotoVideoId`, set by the upload's own field or a later PUT.
Uploads whose files carry the same Apple content identifier are also paired by the server
itself, with whichever match it finds first, even a trashed one. `remote-asset-01` is a
Live Photo from the start. The playback clip is made with ffmpeg
at startup, or taken from `--video FILE`.

OAuth is off by default, as on a stock server. `--oauth` turns it on and serves
a stand-in identity provider at /mock-idp/authorize that redirects to the
app.immich callback, checking state and the PKCE S256 challenge on the way back
exactly as the real server does. `--no-password-login` and `--oauth-auto-launch`
mirror the matching admin settings.

Uploads are remembered, so `GET /api/assets/{id}` describes them the way a real
server does, and they reach `sync/stream` like any other change. Trash behaves as
v3.2.4's was observed to: `DELETE /api/assets` without `force` trashes, keeping the
asset and its checksum, and the next stream re-sends it with `deletedAt` set;
`bulk-upload-check` reports `isTrashed` for it; uploading its bytes again answers
200 `duplicate` with the trashed asset's id; `POST /api/trash/restore/assets`
answers 200 `{"count": n}` and the asset is re-sent live. `force: true` purges and
sends `AssetDeleteV1`. `PUT /api/assets/{id}` with a `dateTimeOriginal` carrying an
offset sets `fileCreatedAt` to that instant and `localDateTime` to its wall-clock
time; a "Z" value sets the zone to UTC, as the real server does.

`POST /mock/upload-delay?seconds=N` changes `--upload-delay` while running.
`POST /mock/fail?method=DELETE&path=/api/assets&status=500&count=1` makes the next
`count` matching requests fail with `status`; `POST /mock/fail-uploads?status=502&count=20`
is the same for uploads. `--upload-delay` holds each upload's response back, which keeps the
window between export and link open long enough to edit the photo by hand;
`--save-uploads DIR` writes each uploaded file there, to inspect what arrived.

Test credentials: MOCK_EMAIL / MOCK_PASSWORD, or API key MOCK_API_KEY.
"""

import argparse
import os
import re
import secrets
import time

import base64
import hashlib
import json
import struct
import zlib
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlencode, urlparse

PORT = 4567
TOKEN = "mock-access-token"
SERVER_VERSION = "v3.1.0"
MOCK_EMAIL = "dave@example.com"
MOCK_PASSWORD = "biscuit"
MOCK_API_KEY = "mock-api-key"
# Rejects every credential, as a server does once a session has been revoked.
EXPIRE_SESSIONS = False
# A pending sync reset for the (single) session; see --sync-reset.
PENDING_SYNC_RESET = False
FEATURES = {"oauth": False, "oauthAutoLaunch": False, "passwordLogin": True}
# code -> (state, code_challenge), issued by the stand-in identity provider
OAUTH_CODES = {}
# state -> code_challenge, recorded by /api/oauth/authorize
OAUTH_PENDING = {}

LOGIN_RESPONSE = {
    "accessToken": TOKEN, "userId": "user-1", "userEmail": MOCK_EMAIL, "name": "Dave",
    "profileImagePath": "", "isAdmin": False, "shouldChangePassword": False, "isOnboarded": True,
}

# Vivid, saturated colours that stand out against the generated local library.
COLOURS = [
    (20, 20, 20), (240, 240, 240), (255, 0, 128), (0, 200, 255),
    (255, 200, 0), (140, 0, 255), (0, 255, 140), (255, 80, 0),
    (0, 90, 255), (200, 255, 0), (255, 0, 40), (0, 255, 255),
]


def solid_png(width, height, rgb):
    """Builds a solid-colour PNG without any imaging library."""
    raw = b""
    row = bytes(rgb) * width
    for _ in range(height):
        raw += b"\x00" + row

    def chunk(tag, data):
        return (struct.pack(">I", len(data)) + tag + data
                + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF))

    header = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return (b"\x89PNG\r\n\x1a\n"
            + chunk(b"IHDR", header)
            + chunk(b"IDAT", zlib.compress(raw, 6))
            + chunk(b"IEND", b""))


def build_assets():
    now = datetime.now(timezone.utc)
    assets = []
    for i in range(12):
        # Interleave with the local library: a few today, the rest spread back.
        captured = now - timedelta(days=[0, 0, 1, 2, 4, 6, 9, 12, 16, 23, 38, 52][i],
                                   hours=i)
        is_video = (i == 5)
        assets.append({
            "id": f"remote-asset-{i:02d}",
            # v3.1.0 does not echo these back, so the mock must not either — the client
            # cannot rely on them for facet linking (D5).
            "deviceAssetId": None,
            "deviceId": None,
            "width": 4000 if not is_video else 1920,
            "height": 3000 if not is_video else 1080,
            "type": "VIDEO" if is_video else "IMAGE",
            "originalFileName": f"immich-{i:02d}.{'mp4' if is_video else 'jpg'}",
            # Real Immich returns SHA-1 base64-encoded, NOT hex. Mirroring that here is what
            # exposes checksum-normalisation bugs in the client (verified against v3.1.0).
            "checksum": base64.b64encode(hashlib.sha1(f"mock-{i}".encode()).digest()).decode(),
            "fileCreatedAt": captured.isoformat(),
            "fileModifiedAt": captured.isoformat(),
            "localDateTime": captured.isoformat(),
            "updatedAt": now.isoformat(),
            # Real v3.1.0 sends integer MILLISECONDS for videos and null for images.
            "duration": 37000 if is_video else None,
            "isTrashed": False,
            "isOffline": False,
            "livePhotoVideoId": None,
            "exifInfo": {
                "make": "Immich",
                "model": f"Server Camera {i % 3 + 1}",
                "lensModel": "Mock 35mm",
                "fNumber": 2.8,
                "focalLength": 35,
                "iso": 200,
                "exposureTime": "1/250",
                "latitude": 48.8584 + i * 0.01,
                "longitude": 2.2945 + i * 0.01,
                "city": "Paris",
                "state": "Ile-de-France",
                "country": "France",
                "fileSizeInByte": 2_500_000 + i * 1000,
                "exifImageWidth": 4000 if not is_video else 1920,
                "exifImageHeight": 3000 if not is_video else 1080,
                "dateTimeOriginal": captured.isoformat(),
                "description": None,
            },
        })
    # A Live Photo: the hidden video comes as an asset of its own.
    motion = dict(assets[5], id="remote-asset-90", originalFileName="immich-01.mov",
                  checksum=base64.b64encode(hashlib.sha1(b"mock-motion").digest()).decode(),
                  visibility="hidden", duration=3000,
                  **{k: assets[1][k] for k in ("fileCreatedAt", "fileModifiedAt", "localDateTime")})
    assets[1]["livePhotoVideoId"] = motion["id"]
    assets.append(motion)
    return assets


ASSETS = build_assets()
# Checkpoint type -> last ack, as the server keeps per session.
SYNC_CHECKPOINTS = {}
VIDEO_PATH = None


def sync_lines(types):
    """Every line not yet acked: the user's assets and their EXIF, then partner sharing."""
    lines = []
    if "AssetsV2" in types:
        for asset in sorted(all_assets(), key=lambda a: ASSET_SEQ.get(a["id"], 0)):
            seq = ASSET_SEQ.get(asset["id"], 0)
            lines.append({"type": "AssetV2", "ack": f"AssetV2|{seq:012d}", "data": {
                "id": asset["id"], "ownerId": "user-1",
                "originalFileName": asset["originalFileName"], "thumbhash": None,
                "checksum": asset["checksum"], "fileCreatedAt": asset["fileCreatedAt"],
                "fileModifiedAt": asset["fileModifiedAt"], "createdAt": asset["updatedAt"],
                "localDateTime": asset["localDateTime"], "duration": asset["duration"],
                "type": asset["type"], "deletedAt": TRASHED_AT.get(asset["id"]), "isFavorite": asset.get("isFavorite", False),
                "visibility": asset.get("visibility", "timeline"),
                "livePhotoVideoId": asset["livePhotoVideoId"], "stackId": None,
                "libraryId": None, "width": asset["width"], "height": asset["height"],
                "isEdited": False}})
        for asset_id, seq in sorted(PURGED.items(), key=lambda item: item[1]):
            lines.append({"type": "AssetDeleteV1", "ack": f"AssetDeleteV1|{seq:012d}",
                          "data": {"assetId": asset_id}})
    if "AssetExifsV1" in types:
        for asset in ASSETS:
            exif = asset["exifInfo"]
            lines.append({"type": "AssetExifV1", "ack": f"AssetExifV1|{asset['id']}", "data": {
                "assetId": asset["id"], "orientation": "1", "modifyDate": None, "timeZone": None,
                "projectionType": None, "profileDescription": None, "rating": None, "fps": None,
                **exif}})
    lines += partner_sync_lines(types)
    unacked = [line for line in lines if is_unacked(line)]
    unacked.append({"type": "SyncCompleteV1", "ack": "SyncCompleteV1|now", "data": {}})
    return unacked


def make_video():
    """A short real clip, so AVPlayer has something genuine to decode."""
    path = os.path.join(os.environ.get("TMPDIR", "/tmp"), "mock-immich-playback.mp4")
    if not os.path.exists(path):
        import subprocess
        subprocess.run(["ffmpeg", "-loglevel", "error", "-y", "-f", "lavfi",
                        "-i", "testsrc=duration=37:size=1280x720:rate=30",
                        "-f", "lavfi", "-i", "sine=frequency=440:duration=37",
                        "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac",
                        "-movflags", "+faststart", "-shortest", path], check=True)
    return path

# Partner sharing, in v3.2.4's sync-line shapes. Ids only need to be stable strings here.
USER_ID = "user-1"
PARTNERS = [("partner-alice", "Alice", "alice@example.com"),
            ("partner-carol", "Carol", "carol@example.com")]
PARTNER_COUNT = 1
# Someone the user shares *with*. Their library is not visible to the user.
SHARED_WITH = ("partner-bob", "Bob", "bob@example.com")


def build_partner_assets(owner_id, count):
    now = datetime.now(timezone.utc)
    assets = []
    for i in range(count):
        captured = now - timedelta(days=i * 3 + 1, hours=i)
        is_video = (i == 4)
        assets.append({
            "id": f"{owner_id}-asset-{i:02d}",
            "ownerId": owner_id,
            "originalFileName": f"{owner_id}-{i:02d}.{'mp4' if is_video else 'jpg'}",
            "thumbhash": None,
            "checksum": base64.b64encode(hashlib.sha1(f"{owner_id}-{i}".encode()).digest()).decode(),
            "fileCreatedAt": captured.isoformat(),
            "fileModifiedAt": captured.isoformat(),
            "createdAt": now.isoformat(),
            "localDateTime": captured.isoformat(),
            "duration": 12000 if is_video else None,
            "type": "VIDEO" if is_video else "IMAGE",
            "deletedAt": None,
            "isFavorite": False,
            # One archived asset, which must not show.
            "visibility": "archive" if i == 7 else "timeline",
            "livePhotoVideoId": None,
            "stackId": None,
            "libraryId": None,
            "width": 1920 if is_video else 3000,
            "height": 1080 if is_video else 4000,
            "isEdited": False,
        })
    return assets


def user_line(entity_type, user_id, name, email):
    return {"type": entity_type, "ack": f"{entity_type}|{user_id}",
            "data": {"id": user_id, "name": name, "email": email, "avatarColor": None,
                     "deletedAt": None, "hasProfileImage": False,
                     "profileChangedAt": "2026-01-01T00:00:00.000Z"}}


def partner_sync_lines(types):
    """Every partner-sharing line, acked or not."""
    partners = PARTNERS[:PARTNER_COUNT]
    lines = []
    if "AuthUsersV1" in types:
        lines.append(user_line("AuthUserV1", USER_ID, "Dave", MOCK_EMAIL))
    if "UsersV1" in types:
        lines.append(user_line("UserV1", USER_ID, "Dave", MOCK_EMAIL))
        for user in partners + [SHARED_WITH]:
            lines.append(user_line("UserV1", *user))
    if "PartnersV1" in types:
        for partner_id, _, _ in partners:
            lines.append({"type": "PartnerV1", "ack": f"PartnerV1|{partner_id}",
                          "data": {"sharedById": partner_id, "sharedWithId": USER_ID,
                                   "inTimeline": False}})
        lines.append({"type": "PartnerV1", "ack": f"PartnerV1|{SHARED_WITH[0]}",
                      "data": {"sharedById": USER_ID, "sharedWithId": SHARED_WITH[0],
                               "inTimeline": False}})
    partner_assets = [a for partner_id, _, _ in partners for a in build_partner_assets(partner_id, 18)]
    if "PartnerAssetsV2" in types:
        # A first request has no upsert checkpoint, so the server sends every asset as an
        # upsert and records the backfills as already complete.
        for asset in partner_assets:
            lines.append({"type": "PartnerAssetV2", "ack": f"PartnerAssetV2|{asset['id']}",
                          "data": asset})
    if "PartnerAssetExifsV1" in types:
        for i, asset in enumerate(partner_assets):
            lines.append({"type": "PartnerAssetExifV1", "ack": f"PartnerAssetExifV1|{asset['id']}",
                          "data": {"assetId": asset["id"], "description": None,
                                   "exifImageWidth": asset["width"], "exifImageHeight": asset["height"],
                                   "fileSizeInByte": 2_000_000, "orientation": "1",
                                   "dateTimeOriginal": asset["fileCreatedAt"], "modifyDate": None,
                                   "timeZone": None, "latitude": 51.5 + i * 0.01,
                                   "longitude": -0.12 + i * 0.01, "projectionType": None,
                                   "city": "London", "state": None, "country": "United Kingdom",
                                   "make": "Partner", "model": "Phone", "lensModel": None,
                                   "fNumber": 1.8, "focalLength": 5.1, "iso": 64,
                                   "exposureTime": "1/120", "profileDescription": None,
                                   "rating": None, "fps": None}})
    return lines
REQUEST_LOG = []
# Every asset change takes the next number, and an AssetV2/AssetDeleteV1 checkpoint is the
# last number acked: what the real server's time-ordered ack ids amount to.
CHANGE_SEQ = [0]
ASSET_SEQ = {}          # asset id -> number of its latest change
PURGED = {}             # asset id -> number of its hard delete
TRASHED_AT = {}         # asset id -> deletedAt
SEQ_TYPES = ("AssetV2", "AssetDeleteV1")
FAILURES = []           # [method, path, status, remaining]


def touch(asset_id):
    CHANGE_SEQ[0] += 1
    ASSET_SEQ[asset_id] = CHANGE_SEQ[0]


def iso_z(moment):
    return moment.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.") \
        + f"{moment.microsecond // 1000:03d}Z"


def all_assets():
    return list(ASSETS) + list(UPLOADED_ASSETS.values())


def find_asset(asset_id):
    if asset_id in UPLOADED_ASSETS:
        return UPLOADED_ASSETS[asset_id]
    partners = [a for partner_id, _, _ in PARTNERS[:PARTNER_COUNT] for a in build_partner_assets(partner_id, 18)]
    return next((a for a in ASSETS + partners if a["id"] == asset_id), None)


def link_live_photo(still, motion):
    still["livePhotoVideoId"] = motion["id"]
    motion["visibility"] = "hidden"
    touch(still["id"])
    touch(motion["id"])
    print(f"  LIVE PHOTO {still['id']} -> {motion['id']}", flush=True)


def pair_by_identifier(asset, data):
    """MetadataService.linkLivePhotos: pairs with the first asset sharing the identifier."""
    match = re.search(rb"[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}", data)
    if not match:
        return
    asset["contentIdentifier"] = match.group(0).decode()
    other = next((a for a in UPLOADED_ASSETS.values()
                  if a is not asset and a["type"] != asset["type"]
                  and a.get("contentIdentifier") == asset["contentIdentifier"]), None)
    if other is None:
        return
    print("  paired by content identifier:", flush=True)
    link_live_photo(*((other, asset) if asset["type"] == "VIDEO" else (asset, other)))


def checksum_hex(asset):
    return base64.b64decode(asset["checksum"]).hex() if asset.get("checksum") else None


def is_unacked(line):
    kind, _, position = line["ack"].partition("|")
    if kind not in SYNC_CHECKPOINTS:
        return True
    if kind in SEQ_TYPES:
        return int(position) > int(SYNC_CHECKPOINTS[kind].split("|")[1])
    return False


for _asset in ASSETS:
    touch(_asset["id"])

# checksum -> server asset id, so bulk-upload-check can report duplicates
UPLOADED_CHECKSUMS = {}
UPLOAD_COUNT = []
# server asset id -> AssetResponseDto, for GET /api/assets/{id}
UPLOADED_ASSETS = {}
# server asset id -> the uploaded file's bytes, for GET /api/assets/{id}/original
UPLOADED_DATA = {}
UPLOAD_DELAY = 0.0
SAVE_UPLOADS = None


def multipart_parts(raw):
    """(fields, filename, file bytes) from a multipart/form-data body."""
    boundary = raw.split(b"\r\n", 1)[0]
    fields, filename, data = {}, None, b""
    for part in raw.split(boundary)[1:]:
        if part.startswith(b"--"):
            break
        head, _, body = part.partition(b"\r\n\r\n")
        body = body[:-2] if body.endswith(b"\r\n") else body
        name = re.search(rb'name="([^"]*)"', head)
        file_match = re.search(rb'filename="([^"]*)"', head)
        if file_match:
            filename, data = file_match.group(1).decode(), body
        elif name:
            fields[name.group(1).decode()] = body.decode(errors="replace")
    return fields, filename, data


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass  # keep stdout for our own summary

    def _send(self, code, payload, content_type="application/json"):
        body = payload if isinstance(payload, bytes) else json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _send_range(self, file_path, content_type):
        """Serves a file whole or by `Range: bytes=a-b`, as Immich does for playback."""
        with open(file_path, "rb") as f:
            data = f.read()
        match = re.match(r"bytes=(\d*)-(\d*)", self.headers.get("Range", ""))
        if not match:
            self.send_response(200)
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return
        start = int(match.group(1)) if match.group(1) else len(data) - int(match.group(2))
        end = int(match.group(2)) if match.group(1) and match.group(2) else len(data) - 1
        end = min(end, len(data) - 1)
        chunk = data[start:end + 1]
        print(f"  range {start}-{end}/{len(data)}", flush=True)
        self.send_response(206)
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Range", f"bytes {start}-{end}/{len(data)}")
        self.send_header("Content-Length", str(len(chunk)))
        self.end_headers()
        self.wfile.write(chunk)

    def _injected_failure(self, method, path):
        """True when a /mock/fail rule answered this request."""
        for rule in FAILURES:
            if rule[0] == method and rule[1] == path and rule[3] > 0:
                rule[3] -= 1
                print(f"  injected failure: {rule[2]} ({rule[3]} left)", flush=True)
                self._send(rule[2], {"message": "injected failure"})
                return True
        return False

    def _authorized(self):
        if EXPIRE_SESSIONS:
            return False
        return (self.headers.get("Authorization") == f"Bearer {TOKEN}"
                or self.headers.get("x-api-key") == MOCK_API_KEY)

    def do_GET(self):
        path = self.path.split("?")[0]
        REQUEST_LOG.append(("GET", path))
        print(f"GET  {self.path}", flush=True)

        if path == "/api/server/ping":
            return self._send(200, {"res": "pong"})

        if path == "/api/server/version":
            major, minor, patch = (int(p) for p in SERVER_VERSION.lstrip("v").split("."))
            return self._send(200, {"major": major, "minor": minor, "patch": patch,
                                    "prerelease": None})

        if path == "/api/server/features":
            return self._send(200, {"smartSearch": True, "facialRecognition": True,
                                    "duplicateDetection": True, "map": False,
                                    "reverseGeocoding": True, "importFaces": False,
                                    "sidecar": True, "search": True, "trash": True, "ocr": True,
                                    "configFile": False, "email": False,
                                    "realtimeTranscoding": False, **FEATURES})

        if path == "/api/server/config":
            return self._send(200, {"loginPageMessage": "", "trashDays": 30,
                                    "userDeleteDelay": 7, "oauthButtonText": "Login with OAuth",
                                    "isInitialized": True, "isOnboarded": True,
                                    "externalDomain": "", "publicUsers": True,
                                    "maintenanceMode": False, "minFaces": 3})

        if path == "/.well-known/immich":
            return self._send(200, {"api": {"endpoint": "/api"}})

        if path == "/api/server/about":
            # Authenticated on a real server: 401 without a token.
            if not self._authorized():
                return self._send(401, {"message": "Authentication required"})
            return self._send(200, {"version": SERVER_VERSION, "versionUrl": ""})

        if path == "/mock-idp/authorize":
            query = parse_qs(urlparse(self.path).query)
            code = secrets.token_urlsafe(12)
            state = query.get("state", [""])[0]
            OAUTH_CODES[code] = (state, query.get("code_challenge", [""])[0])
            target = f"{query['redirect_uri'][0]}?code={code}&state={state}"
            page = (f"<html><body style='font:20px -apple-system;padding:40px'>"
                    f"<h2>Mock identity provider</h2>"
                    f"<p><a id='approve' href='{target}'>Approve sign-in</a></p>"
                    f"<p><a href='{query['redirect_uri'][0]}?error=access_denied"
                    f"&error_description=User+declined&state={state}'>Decline</a></p>"
                    f"</body></html>").encode()
            return self._send(200, page, content_type="text/html")

        if path == "/api/users/me":
            if not self._authorized():
                return self._send(401, {"message": "unauthorized"})
            return self._send(200, {"id": "user-1", "email": "dave@example.com", "name": "Dave"})

        if path.startswith("/api/assets/") and path.count("/") == 3:
            if not self._authorized():
                return self._send(401, {"message": "unauthorized"})
            asset = find_asset(path.split("/")[3])
            if asset is None:
                return self._send(404, {"message": "Asset not found"})
            return self._send(200, asset)

        if path.startswith("/api/assets/") and path.endswith("/original"):
            if not self._authorized():
                return self._send(401, {"message": "unauthorized"})
            asset_id = path.split("/")[3]
            data = UPLOADED_DATA.get(asset_id)
            if data is None:
                if "asset-" not in asset_id:
                    return self._send(404, {"message": "Asset not found"})
                # Synthetic assets, a partner's included, have no file; any picture will do.
                index = int(asset_id.split("-")[-1])
                if (find_asset(asset_id) or {}).get("type") == "VIDEO":
                    with open(VIDEO_PATH, "rb") as f:
                        return self._send(200, f.read(), content_type="application/octet-stream")
                data = solid_png(1200, 800, COLOURS[index % len(COLOURS)])
            return self._send(200, data, content_type="application/octet-stream")

        if path.startswith("/api/assets/") and path.endswith("/video/playback"):
            if not self._authorized():
                return self._send(401, {"message": "unauthorized"})
            return self._send_range(VIDEO_PATH, "video/mp4")

        if path.startswith("/api/assets/") and path.endswith("/thumbnail"):
            if not self._authorized():
                return self._send(401, {"message": "unauthorized"})
            asset_id = path.split("/")[3]
            index = int(asset_id.split("-")[-1]) if asset_id.split("-")[-1].isdigit() else 0
            size = 512 if "preview" in self.path else 256
            return self._send(200, solid_png(size, size, COLOURS[index % len(COLOURS)]),
                              content_type="image/png")

        return self._send(404, {"message": "not found"})

    def do_POST(self):
        global PENDING_SYNC_RESET
        path = self.path.split("?")[0]
        length = int(self.headers.get("Content-Length", 0))
        raw = self.rfile.read(length) if length else b"{}"
        if path == "/api/assets":
            pass  # raw holds the multipart body; only its size matters here
        REQUEST_LOG.append(("POST", path))
        print(f"POST {path}  body={raw[:120]!r}", flush=True)

        if path in ("/mock/fail", "/mock/fail-uploads"):
            query = parse_qs(urlparse(self.path).query)
            method = query.get("method", ["POST"])[0]
            target = "/api/assets" if path == "/mock/fail-uploads" else query["path"][0]
            FAILURES.append([method, target, int(query.get("status", ["500"])[0]),
                             int(query.get("count", ["1"])[0])])
            print(f"  will fail {FAILURES[-1]}", flush=True)
            return self._send(204, b"", content_type="application/json")
        if path == "/mock/upload-delay":
            global UPLOAD_DELAY
            UPLOAD_DELAY = float(parse_qs(urlparse(self.path).query).get("seconds", ["0"])[0])
            print(f"  upload delay now {UPLOAD_DELAY:g}s", flush=True)
            return self._send(204, b"", content_type="application/json")
        if self._injected_failure("POST", path):
            return

        if path == "/api/auth/login":
            if not FEATURES["passwordLogin"]:
                return self._send(401, {"message": "Login with username and password is disabled."})
            body = json.loads(raw or b"{}")
            if body.get("email") != MOCK_EMAIL or body.get("password") != MOCK_PASSWORD:
                return self._send(401, {"message": "Incorrect email or password"})
            return self._send(201, LOGIN_RESPONSE)

        if path == "/api/auth/logout":
            if not self._authorized():
                return self._send(401, {"message": "Authentication required"})
            return self._send(200, {"successful": True, "redirectUri": "/auth/login?autoLaunch=0"})

        if path == "/api/oauth/authorize":
            if not FEATURES["oauth"]:
                return self._send(400, {"message": "OAuth is not enabled"})
            body = json.loads(raw or b"{}")
            OAUTH_PENDING[body.get("state")] = body.get("codeChallenge")
            host = self.headers.get("Host", f"127.0.0.1:{PORT}")
            query = urlencode({"redirect_uri": body["redirectUri"], "state": body.get("state", ""),
                               "code_challenge": body.get("codeChallenge", ""),
                               "code_challenge_method": "S256"})
            return self._send(201, {"url": f"http://{host}/mock-idp/authorize?{query}"})

        if path == "/api/oauth/callback":
            if not FEATURES["oauth"]:
                return self._send(400, {"message": "OAuth is not enabled"})
            body = json.loads(raw or b"{}")
            query = parse_qs(urlparse(body.get("url", "")).query)
            code = query.get("code", [""])[0]
            issued = OAUTH_CODES.pop(code, None)
            if not body.get("state") or not body.get("codeVerifier"):
                return self._send(400, {"message": "OAuth state is missing"})
            verifier_hash = base64.urlsafe_b64encode(
                hashlib.sha256(body["codeVerifier"].encode()).digest()).rstrip(b"=").decode()
            if (issued is None or issued[0] != body["state"]
                    or issued[1] != verifier_hash):
                print("  OAuth callback rejected: state or PKCE mismatch", flush=True)
                return self._send(400, {"message": "OAuth login failed"})
            print("  OAuth callback accepted: state and PKCE verified", flush=True)
            return self._send(201, LOGIN_RESPONSE)

        if path == "/api/sync/stream":
            if not self._authorized():
                return self._send(401, {"message": "Authentication required"})
            if self.headers.get("x-api-key"):
                return self._send(403, {"message": "Sync endpoints cannot be used with API keys"})
            body = json.loads(raw or b"{}")
            if body.get("reset"):
                SYNC_CHECKPOINTS.clear()
                # A replay describes what exists; deletes are only reported to a session
                # that saw the asset.
                PURGED.clear()
                PENDING_SYNC_RESET = False
            if PENDING_SYNC_RESET:
                line = json.dumps({"type": "SyncResetV1", "data": {}, "ack": "SyncResetV1|reset"})
                print("  sync/stream: SyncResetV1", flush=True)
                return self._send(200, (line + "\n").encode(),
                                  content_type="application/jsonlines+json")
            lines = sync_lines(body.get("types", []))
            print(f"  sync/stream: {len(lines)} lines "
                  f"({sum(1 for l in lines if l['type'] == 'PartnerAssetV2')} partner assets)", flush=True)
            payload = "".join(json.dumps(line) + "\n" for line in lines).encode()
            return self._send(200, payload, content_type="application/jsonlines+json")

        if path == "/api/sync/ack":
            if not self._authorized():
                return self._send(401, {"message": "Authentication required"})
            if self.headers.get("x-api-key"):
                return self._send(403, {"message": "Sync endpoints cannot be used with API keys"})
            for ack in json.loads(raw or b"{}").get("acks", []):
                if ack.startswith("SyncResetV1|"):
                    # As the real server: a reset ack drops every checkpoint, and the rest of
                    # the batch with it.
                    SYNC_CHECKPOINTS.clear()
                    PENDING_SYNC_RESET = False
                    break
                SYNC_CHECKPOINTS[ack.split("|")[0]] = ack
            print(f"  sync/ack: checkpoints now {sorted(SYNC_CHECKPOINTS)}", flush=True)
            return self._send(204, b"", content_type="application/json")

        if path == "/api/assets/bulk-upload-check":
            if not self._authorized():
                return self._send(401, {"message": "unauthorized"})
            body = json.loads(raw or b"{}")
            results = []
            for item in body.get("assets", []):
                known = item["checksum"] in UPLOADED_CHECKSUMS
                result = {
                    "id": item["id"],
                    "action": "reject" if known else "accept",
                    "reason": "duplicate" if known else None,
                    "assetId": UPLOADED_CHECKSUMS.get(item["checksum"]),
                }
                if known:
                    result["isTrashed"] = UPLOADED_CHECKSUMS[item["checksum"]] in TRASHED_AT
                results.append(result)
            print(f"  bulk-upload-check: {len(results)} items, "
                  f"{sum(1 for r in results if r['action'] == 'reject')} duplicates", flush=True)
            return self._send(200, {"results": results})

        if path == "/api/assets":
            if not self._authorized():
                return self._send(401, {"message": "unauthorized"})
            checksum = self.headers.get("x-immich-checksum", "")
            if checksum in UPLOADED_CHECKSUMS:
                # As the real server does: the same bytes again are a duplicate of the asset
                # already holding them, not a second asset.
                existing = UPLOADED_CHECKSUMS[checksum]
                print(f"  UPLOAD duplicate of {existing}", flush=True)
                return self._send(200, {"id": existing, "status": "duplicate"})
            new_id = f"uploaded-{len(UPLOAD_COUNT):04d}"
            UPLOADED_CHECKSUMS[checksum] = new_id
            UPLOAD_COUNT.append(new_id)
            fields, filename, data = multipart_parts(raw)
            now = datetime.now(timezone.utc).isoformat()
            UPLOADED_ASSETS[new_id] = {
                "id": new_id,
                "type": "VIDEO" if (filename or "").lower().endswith((".mov", ".mp4")) else "IMAGE",
                "originalFileName": filename,
                # Base64, as the real server reports it; the upload header carries hex.
                "checksum": base64.b64encode(bytes.fromhex(checksum)).decode() if checksum else None,
                "fileCreatedAt": fields.get("fileCreatedAt"),
                "fileModifiedAt": fields.get("fileModifiedAt"),
                "localDateTime": fields.get("fileCreatedAt"),
                "updatedAt": now,
                # Metadata extraction has not run on a just-uploaded asset.
                "width": None,
                "height": None,
                "duration": None,
                "isTrashed": False,
                "isOffline": False,
                "livePhotoVideoId": None,
                "visibility": fields.get("visibility", "timeline"),
                "exifInfo": None,
            }
            touch(new_id)
            motion = find_asset(fields.get("livePhotoVideoId", ""))
            if motion is not None:
                link_live_photo(UPLOADED_ASSETS[new_id], motion)
            pair_by_identifier(UPLOADED_ASSETS[new_id], data)
            UPLOADED_DATA[new_id] = data
            if SAVE_UPLOADS and filename:
                with open(os.path.join(SAVE_UPLOADS, f"{new_id}-{filename}"), "wb") as f:
                    f.write(data)
            print(f"  UPLOAD #{len(UPLOAD_COUNT)} {new_id} {filename} checksum={checksum[:16]}... "
                  f"bytes={len(data)}", flush=True)
            if UPLOAD_DELAY:
                print(f"  holding the response for {UPLOAD_DELAY:g}s", flush=True)
                time.sleep(UPLOAD_DELAY)
            return self._send(201, {"id": new_id, "status": "created"})

        if path == "/api/trash/restore/assets":
            if not self._authorized():
                return self._send(401, {"message": "Authentication required"})
            ids = json.loads(raw or b"{}").get("ids", [])
            count = 0
            for asset_id in ids:
                asset = find_asset(asset_id)
                if asset is not None and TRASHED_AT.pop(asset_id, None) is not None:
                    asset["isTrashed"] = False
                    touch(asset_id)
                    count += 1
            print(f"  restored {count} of {ids}", flush=True)
            return self._send(200, {"count": count})

        if path == "/api/search/metadata":
            if not self._authorized():
                return self._send(401, {"message": "unauthorized"})
            body = json.loads(raw or b"{}")
            page = body.get("page", 1)
            # Single page is enough for the fixture set; nextPage null ends the loop.
            items = [a for a in ASSETS if a.get("visibility") != "hidden"] if page == 1 else []
            return self._send(200, {
                "assets": {
                    "items": items,
                    "total": len(ASSETS),
                    "count": len(items),
                    "nextPage": None,
                }
            })

        return self._send(404, {"message": "not found"})

    def do_PUT(self):
        path = self.path.split("?")[0]
        length = int(self.headers.get("Content-Length", 0))
        raw = self.rfile.read(length) if length else b"{}"
        REQUEST_LOG.append(("PUT", path))
        print(f"PUT  {path}  body={raw[:120]!r}", flush=True)
        if self._injected_failure("PUT", path):
            return
        if not self._authorized():
            return self._send(401, {"message": "Authentication required"})
        if path == "/api/assets/copy":
            body = json.loads(raw or b"{}")
            source, target = find_asset(body.get("sourceId")), find_asset(body.get("targetId"))
            if source is None or target is None:
                return self._send(400, {"message": "Not found or no asset.copy access"})
            target["isFavorite"] = source.get("isFavorite", False)
            touch(target["id"])
            return self._send(204, b"")
        asset = find_asset(path.split("/")[-1])
        if asset is None:
            return self._send(404, {"message": "Asset not found"})
        update = json.loads(raw or b"{}")
        if update.get("livePhotoVideoId"):
            motion = find_asset(update["livePhotoVideoId"])
            if motion is None or motion["type"] != "VIDEO":
                return self._send(400, {"message": "Live photo video not found"})
            link_live_photo(asset, motion)
        original = update.get("dateTimeOriginal")
        if original:
            moment = datetime.fromisoformat(original.replace("Z", "+00:00"))
            asset["fileCreatedAt"] = iso_z(moment)
            # Wall-clock time in the given offset, written as if it were UTC.
            asset["localDateTime"] = moment.replace(tzinfo=timezone.utc).strftime(
                "%Y-%m-%dT%H:%M:%S.") + f"{moment.microsecond // 1000:03d}Z"
            touch(asset["id"])
        return self._send(200, asset)

    def do_DELETE(self):
        length = int(self.headers.get("Content-Length", 0))
        raw = self.rfile.read(length) if length else b""
        REQUEST_LOG.append(("DELETE", self.path))
        print(f"DELETE {self.path}  body={raw[:120]!r}", flush=True)
        if self._injected_failure("DELETE", self.path.split("?")[0]):
            return
        if not self._authorized():
            return self._send(401, {"message": "Authentication required"})
        body = json.loads(raw or b"{}")
        now = iso_z(datetime.now(timezone.utc))
        # All or nothing, like the real server.
        ids = dict.fromkeys(body.get("ids", []))
        if any(find_asset(asset_id) is None for asset_id in ids):
            return self._send(400, {"message": "Not found or no asset.delete access"})
        for asset_id in ids:
            asset = find_asset(asset_id)
            if body.get("force"):
                UPLOADED_ASSETS.pop(asset_id, None)
                ASSETS[:] = [a for a in ASSETS if a["id"] != asset_id]
                UPLOADED_CHECKSUMS.pop(checksum_hex(asset), None)
                TRASHED_AT.pop(asset_id, None)
                ASSET_SEQ.pop(asset_id, None)
                CHANGE_SEQ[0] += 1
                PURGED[asset_id] = CHANGE_SEQ[0]
            else:
                asset["isTrashed"] = True
                TRASHED_AT[asset_id] = now
                touch(asset_id)
            print(f"  {'purged' if body.get('force') else 'trashed'} {asset_id}", flush=True)
        return self._send(204, b"", content_type="application/json")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--oauth", action="store_true", help="enable OAuth login")
    parser.add_argument("--oauth-auto-launch", action="store_true")
    parser.add_argument("--no-password-login", action="store_true")
    parser.add_argument("--expire-sessions", action="store_true",
                        help="reject every credential, to exercise re-sign-in")
    parser.add_argument("--port", type=int, default=PORT,
                        help="listen port; a real server's default is 2283")
    parser.add_argument("--no-assets", action="store_true",
                        help="serve an empty library, so no synthetic tiles join the grid")
    parser.add_argument("--upload-delay", type=float, default=0,
                        help="seconds to hold each upload's response")
    parser.add_argument("--save-uploads", metavar="DIR",
                        help="write each uploaded file into DIR")
    parser.add_argument("--sync-reset", action="store_true",
                        help="answer sync streams with SyncResetV1 until the app replays")
    parser.add_argument("--partners", type=int, default=1, choices=range(len(PARTNERS) + 1),
                        help="how many partners share their library with the user")
    parser.add_argument("--video", metavar="FILE",
                        help="clip to serve from /video/playback (default: made with ffmpeg)")
    args = parser.parse_args()
    PARTNER_COUNT = args.partners
    VIDEO_PATH = args.video or make_video()
    UPLOAD_DELAY = args.upload_delay
    SAVE_UPLOADS = args.save_uploads
    PORT = args.port
    if args.no_assets:
        ASSETS = []
    EXPIRE_SESSIONS = args.expire_sessions
    PENDING_SYNC_RESET = args.sync_reset
    FEATURES.update(oauth=args.oauth, oauthAutoLaunch=args.oauth_auto_launch,
                    passwordLogin=not args.no_password_login)
    print(f"Features: {FEATURES}", flush=True)
    print(f"Mock Immich {SERVER_VERSION} on http://127.0.0.1:{PORT} "
          f"({len(ASSETS)} assets)", flush=True)
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
