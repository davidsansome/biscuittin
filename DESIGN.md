# Biscuit Tin — iOS Photo Browser: Design Document

**Status:** Draft v3 — adds the future-proofed rotation architecture (video/Live
Photo rotation in M9) and the performance & responsiveness contract. No code
written yet.
**Target:** Native iOS app (iOS 26+, iPhone-first, iPad-compatible layout).
**Name:** `Biscuit Tin`, shown with a space; one word (`BiscuitTin`) wherever a space is
illegal — the Swift module, the target, the directories and the bundle-id stem.

---

## 1. Overview

Biscuit Tin is a minimal native photo browser that presents a **single merged timeline** of:

- **Local photos and videos** from the device photo library (PhotoKit), and
- **Remote assets** from an optional, user-configured **Immich** server.

The app is fully usable offline and without an account. When an Immich account is
configured, remote assets appear in the same grid, and an optional **sync** feature
uploads local photos and videos to the server.

**Performance is a headline requirement, not a polish item** (see §14): the app
must start effectively instantly, new photos must appear immediately, and no user
interaction may ever wait on I/O or the network.

Core surfaces:

1. **Grid screen** — day/week/month-grouped thumbnail grid, newest first, pinch to
   change column count, long-press for multi-select, backup-status indicator.
   Videos appear as thumbnails with a duration badge.
2. **Viewer** — full-screen pager with swipe navigation, swipe-down dismissal, and a
   toggleable gradient toolbar (back / rotate L / rotate R / edit / delete / share). Swiping up
   pulls up the info panel. Video pages play inline with AVPlayer.
3. **Info sheet** — metadata modal (date, camera, exposure, location map, file info,
   duration for videos).
4. **Settings** — Immich server URL + credentials, sync on/off, sync scope,
   account status.

---

## 2. Goals and Non-Goals

### Goals
- Instant startup, instant appearance of new photos, always-responsive UI (§14).
- Fast, smooth scrolling over very large libraries (100k+ assets).
- One unified timeline; an asset that exists both locally and on the server appears **once**.
- Offline-first: remote metadata and thumbnails are cached; the grid renders without network.
- Videos are first-class: shown in the grid, playable in the viewer, included in sync.
- Destructive/edit actions (rotate, delete) work on both local and remote assets.
  Rotation ships for images in v1 and for videos/Live Photos in M9 — the
  architecture supports all three from day one (D10).
- Reliable background upload sync with a visible "not backed up" count.
- Semantic photo search that works fully offline (requirement 15, M10, §19).
- A map of where photos were taken, with the grid filtered to the visible
  region (requirement 16, M11, §20).

### Non-Goals (v1)
- Albums, favorites, people/faces, memories, shared libraries.
  (Search was a non-goal at review; promoted to requirement 15 on 2026-08-29 — §19.)
- Multi-account / multi-server support.
- Downloading remote originals for permanent offline storage (beyond caches).
- Edits other than 90° rotation. (Crop, straighten, light and colour adjustments and resized
  copies were added on 2026-12-22 — §13.5.)
- Live Photo motion playback. (Added on 2026-12-22, with backup of the motion — §23.)

---

## 3. Critical Decisions

These are the load-bearing choices. Each is revisitable at review; everything
downstream assumes them as written.

| # | Decision | Choice | Rationale / Alternatives |
|---|----------|--------|--------------------------|
| **D1** | Minimum iOS version | **iOS 26.0** (was 17.0; raised 2026-10-17) | `BGContinuedProcessingTask` for a user-started backup that survives leaving the app (§12) needs 26.0. Swift Concurrency and SwiftUI maturity came with 17.0 already. |
| **D2** | UI framework | **SwiftUI app shell; UIKit (`UICollectionView`, custom pager) for the grid and viewer**, bridged via `UIViewControllerRepresentable` | LazyVGrid degrades with 100k items, custom pinch-relayout, and custom transitions. UIKit compositional layout + diffable data source is the proven path. Settings/Info/simple chrome stay SwiftUI. |
| **D3** | Media types | **Images, videos, and Live Photos are distinct media kinds from day one** (`MediaKind` enum on every stub; Live Photo pairing tracked in the schema). All appear in the grid and sync in v1. Live Photos displayed and synced as stills until 2026-12-22 (§23); videos play in the viewer. | Modeling the three kinds now (rather than a bool) is what lets M9 rotation and future Live Photo motion land without touching the domain model, DB schema, or timeline. |
| **D4** | Local persistence | **GRDB (SQLite) via SPM** for the remote-asset cache and sync state | We need fast bulk upserts (10k+ rows/sync page), date-bucket GROUP BY queries, and background-thread writes. GRDB is deterministic and testable. Alternative: SwiftData — simpler but weaker for bulk sync workloads and background writing. This is the app's only third-party dependency. |
| **D5** | Unified asset identity | Every displayed asset is an `Asset` with up to two **facets**: a local facet (PHAsset `localIdentifier`) and a remote facet (Immich asset UUID). Facets are linked by **SHA-1 checksum** (Immich's native checksum), with `(deviceId, deviceAssetId)` as a secondary match. | Checksum is the only identity Immich guarantees across upload paths. The link table is persisted so matching is done once, not per-launch. |
| **D6** | Timeline construction | **In-memory merged index** of lightweight `AssetStub` structs (~56 bytes each) sorted by capture date desc, bucketed on demand by day/week/month, published as immutable snapshots. Two additions for performance: **(a)** the index is **persisted as a boot cache** and loaded before anything else at launch (D19); **(b)** library/sync changes are applied **incrementally** to the index, not by full rebuild (D20) — full rebuild remains as the reconciliation fallback. | 200k stubs ≈ 12 MB — acceptable. If profiling shows problems at extreme sizes, the `TimelineStore` API is designed so a windowed implementation can replace the in-memory one without touching the UI. |
| **D7** | Immich auth | Three ways in, one stored credential: **email + password** (`POST /api/auth/login`), **OAuth** (`POST /api/oauth/authorize` → `ASWebAuthenticationSession` → `POST /api/oauth/callback`, with on-device state + PKCE S256), or a user-created **API key**. The token or key is **stored in Keychain**; the password never is. Requests carry `Authorization: Bearer <token>` or `x-api-key: <key>` via `ImmichCredential`. | Matches requirement 13. OAuth and API keys were added with the sign-in flow (Implementation Log, 2026-09-23): servers with `passwordLogin: false` were otherwise impossible to sign in to. |
| **D8** | Immich API surface & versioning | Target **Immich v3.1.0** (current release, confirmed at review); require **server ≥ v3.0** via `GET /api/server/about` at login, failing settings validation with a clear message on older servers. | Implementers **must validate every endpoint path, field, and multipart shape against the v3.1.0 OpenAPI spec** — Immich serves it at `/api/docs` on the target server. The endpoint tables in §7 are the contract to verify, not a substitute for the spec. |
| **D9** | Remote metadata sync strategy | Both full and incremental sync go through **`POST /api/sync/stream`** (`types: [AssetsV2, AssetExifsV1]`), whose cursor Immich tracks server-side per access token: `reset: true` replays the whole library (first sign-in), `reset: false` replays only what changed (foreground, pull-to-refresh, Settings "Refresh Now"). Hard deletes arrive as explicit `AssetDeleteV1` lines in that same stream, so there is **no separate reconciliation sweep** — a delete is visible on the very next sync, not gated behind a weekly cursor. A `reset: true` replay — asked for at sign-in, or by the server with a lone `SyncResetV1` line once the session's checkpoint outlives its 30-day audit retention — **replaces** the cached server rows rather than merging into them (Implementation Log, 2026-10-04). The stream is applied **as it downloads**, committed and acked in chunks about every 2 s, and a replay removes whatever it did not mention only at its end, so the grid never empties meanwhile (Implementation Log, 2026-10-05). Acks are a per-checkpoint watermark (`POST /api/sync/ack`), so each chunk sends only a handful regardless of library size. | Superseded the original paged-`search/metadata` design (below) once the dedicated sync endpoints were confirmed stable against a real v3.1.0 server — see Implementation Log, 2026-09-23. `RemoteLibraryService.syncStream` is still the sole point of contact, so nothing above it changed. Original v1 design, kept for context: full sync paged `search/metadata` (`updatedAfter` cursor for delta), with deletions caught only by a periodic full-ID sweep — weekly, or in principle on pull-to-refresh, though no such control was ever wired up, so in practice a hard delete could sit unsynced for up to 7 days. |
| **D10** | Rotation architecture | Rotation is a **per-facet physical operation dispatched by `MediaKind` to a per-kind strategy** behind one `AssetRotator` protocol. **v1 ships the image strategy**; the video and Live Photo strategies ship in **M9**, but their approach is decided now: **videos rotate losslessly** by rewriting the track transform (remux via `AVMutableMovie`, no re-encode) — locally written as a PhotoKit content-editing output, remotely as download → remux → `PUT /api/assets/{id}/original`; **Live Photos rotate via `PHLivePhotoEditingContext`** (keeps still + paired video consistent) locally, with the remote still replaced like an image. Images: local → PhotoKit content edit (Core Image re-encode). When a local facet exists, the server copy is then **replaced with that local rendition** (upload it, trash the old asset), so both copies hold the same bytes and stay linked by checksum; only a remote-only asset is downloaded, rotated and re-uploaded (a deviation made on 2026-11-15, see the Implementation Log). Both facets are always updated; remote failure → partial-success toast + queued retry (D22 — the queue is what actually catches the remote copy up once the server is reachable again, not just a phrase for the toast). Until M9, non-image rotations are skipped with a reported count. | Immich has no server-side rotate. Pixel rotation (images) keeps Immich thumbnails correct; transform-remux (video) avoids re-encoding multi-GB files and is lossless. The strategy protocol is the day-one commitment; per-kind implementations are additive. |
| **D11** | Delete semantics | The delete button (grid multi-select and viewer) **always deletes everywhere**: local facet via `PHAssetChangeRequest.deleteAssets` (iOS shows its own system confirmation) and remote facet via `DELETE /api/assets` (Immich moves to trash — recoverable server-side). Mixed-facet and remote-only deletes get **one app confirmation dialog** stating exactly what will happen. Local-only deletion is **never** offered through the delete button — it exists only as the separate "Free up space" feature (D18). | Confirmed at review: delete means delete, everywhere; freeing device space is a distinct, clearly-labeled operation. |
| **D12** | Upload sync mechanics | `BGProcessingTask` + **background `URLSession`** upload tasks; dedup before upload via `POST /api/assets/bulk-upload-check` with SHA-1 checksums; checksums computed streaming and cached in SQLite. Sync also runs opportunistically while the app is foregrounded. Videos upload through the same pipeline. | Background URLSession survives suspension; bulk-upload-check avoids re-uploading assets that already exist server-side (critical for first-run against an existing library). |
| **D13** | Thumbnail pipeline | One `ImageLoader` facade over two backends: `PHCachingImageManager` for local facets; URLSession + **two-tier cache (NSCache memory / disk LRU, ~500 MB cap)** for remote thumbnails (`size=thumbnail` for grid, `size=preview` for viewer, original only for rotation/zoom-in). Immich generates thumbnails for videos too, so the pipeline is media-kind-agnostic. No third-party image library. | Keeps dependencies to GRDB only; PhotoKit already is a cache for local. |
| **D14** | HTTP for self-hosted servers | Allow `http://` URLs via ATS exception **`NSAllowsLocalNetworking`** only; non-local plain-HTTP requires the user to acknowledge a warning and we add `NSAllowsArbitraryLoads` gated behind that (documented in settings UI). | Immich is commonly LAN-hosted without TLS. |
| **D15** | Photo library authorization | Request `.readWrite` full access on first launch of the grid. **Limited-library mode is supported read-only-ish**: grid shows the limited selection; sync and rotate of unselected assets obviously unavailable; a banner prompts to expand access. | Simplest correct handling of the iOS limited-photos picker. |
| **D16** | Concurrency model | Swift Concurrency throughout: stores and services are `actor`s or `@MainActor` classes; UI receives immutable snapshots via `AsyncStream`. No Combine except where UIKit interop makes it trivial. | One paradigm for implementing agents to follow. |
| **D17** | Sync scope | When the user signs in to Immich (or first enables sync), they choose between **"Sync all photos & videos"** and **"Sync new items only"**. "New only" anchors at the moment sync is enabled: only assets with `creationDate >= anchor` are queued. In Settings, the user can later **upgrade one-way** from "new only" to "all" (which simply clears the anchor and re-enumerates); there is no downgrade back to "new only". | Confirmed at review. One-way upgrade keeps the state model trivial — downgrading would raise unanswerable questions about already-uploaded assets. |
| **D18** | Free up space (later milestone) | A separate, explicit **"Free Up Space"** action (Settings row, milestone M8) deletes the **photo library copy only** (with iCloud Photos, that means iCloud and every device) of assets that verifiably exist on the server: `hasLocal && hasRemote`, checksum-linked, `backup_state = uploaded` (or server-confirmed duplicate). Shows candidate count + estimated reclaimable bytes, one confirmation, then a single batched PhotoKit delete (one system prompt). Never reachable through the delete button. | Confirmed at review as a distinct feature from delete. Checksum-verified linkage is the safety gate. |
| **D19** | Instant startup: boot cache + staged init | At `scenePhase` background (and after each index change, debounced), `TimelineStore` serializes its stub index + current grouping to a **compact binary boot cache** (single flat file, versioned header). At launch, the grid renders **from the boot cache before PhotoKit or GRDB are touched** — target first grid frame < 300 ms cold. PhotoKit authorization check, live re-index, delta sync, and `SyncEngine` all start **after** the first frame is committed, in that order of priority. Cache staleness is invisible: the live index reconciles via diffable-snapshot diff (cells fade in/out, scroll position preserved). A missing/corrupt/version-mismatched cache falls back to the normal path. | The single biggest startup cost is enumerating PhotoKit + querying SQLite before showing anything. Rendering yesterday's index instantly and reconciling quietly is how Photos-class apps feel instant. Flat file (not GRDB) so the read is one `mmap`-friendly sequential load with zero SQLite warm-up on the critical path. |
| **D20** | Responsiveness contract | Codified rules in §14 that all implementing agents must follow: incremental index updates (no full rebuild on the change path), optimistic mutations with rollback, zero awaits in gesture/tap handlers, zero synchronous I/O or image decode on the main thread, all network calls cancellable + off-main with the UI never blocked on them. | These are architectural obligations, not optimizations — several APIs below (e.g. `applyChange`, `ActionOutcome` rollback tokens) exist specifically to make the fast path the only path. |

| **D21** | Search architecture | **Fully on-device semantic search**: a bundled CLIP-family model embeds every asset locally; queries are embedded and ranked on-device. The Immich server is not involved in any search. | The requirement is offline search, and the server can never index local-only photos. Rejected: (a) `POST /api/search/smart` — verified working on the live v3.1.0 server, but online-only and blind to assets not yet uploaded; (b) exporting the server's pgvector embeddings — no API exposes them (verified: search endpoints return assets, never vectors), it would couple us to the server's model choice, and still misses local-only photos. One code path that always works beats two that each sometimes do. |

| **D22** | Pending-edit retry queue | A local edit whose remote leg fails (verified live: rotating with the server unreachable) is queued in `pending_edits` and retried once the network is back — on launch/foreground (`StartupSequencer`, after a successful `syncStream`) and from `SyncEngine`'s existing background task, not a new `BGTaskScheduler` registration. The table is generalised over `edit_type` (`rotation` today) so a future edit kind adds a case, not a schema change. Reconciliation takes one of two shapes, chosen by whether a local facet exists: **state-based** when it does — PhotoKit content edits are always baked into pixels (D10), so the local asset's *current* rendition already is the final state however many edits landed on it offline, in whatever order, and the processor re-reads it fresh rather than storing an operation to replay; **operation-replay** when it does not (a remote-only asset) — there is no local truth to fall back on, so the queued row carries a small JSON `payload` (`{"clockwise": true}`) and the retry redoes that operation against whatever the remote currently holds, the same model the online path already uses. Both shapes are last-writer-wins against a concurrent remote-side change — a deliberate, named trade-off, not conflict resolution. Retries back off (1 minute doubling to 6 hours) and never stop; having no network or being signed out is not counted; a server error is, so that one edit it keeps refusing does not block the rest. A replacement that uploaded but did not retire the old asset is remembered (`uploaded_id`) and the retry finishes it rather than uploading again. Edits made outside the app after an upload are found by `backup_state.modified_at` and queued here (2026-11-15). | Rejected: storing a rotation *delta* (net quarter-turns) queued against every failure. It compounds a wrong assumption — that the remote's state when the delta is later replayed still matches whatever it was when the delta was recorded — which a concurrent server-side edit (or just time passing) breaks silently. State-based reconciliation for the local-backed case removes the assumption entirely rather than trying to track it correctly. |
| **D22** | Search model & packaging | **MobileCLIP-S0** CoreML pair (image + text encoder, ~110 MB fp16, 512-dim) from Apple's official `apple/coreml-mobileclip` release, fetched at build time by a `Tools/fetch_models.sh` script (not committed to git) and bundled into the app; CLIP BPE tokenizer implemented in Swift with the vocab bundled. Every embedding row records `model_version`; a model upgrade triggers a staged re-embed. | S0's zero-shot quality ≈ OpenAI ViT-B/16 — *better* than the server's default ViT-B-32 — at a fraction of the latency. Matching the server's exact model buys nothing (embeddings never cross the wire, D21). MobileCLIP2 or S2 are drop-in upgrades behind `model_version` if quality disappoints; decided by measurement, not up front. |
| **D23** | Embedding store & query path | Embeddings live in a GRDB table keyed by `AssetID.raw`: 512-dim **fp16 blobs** (1 KB/asset). Queries run as a **brute-force cosine scan** via Accelerate in chunks, returning the **top-K (200) ranked** — no similarity threshold, no ANN index. | At 100k assets a full scan is ~50M multiply-adds — milliseconds on any supported device — and fp16 keeps 100k assets ≈ 100 MB on disk, ~1 MB per 1k in the scan cache. CLIP thresholds are notoriously model- and query-dependent; ranking (as Immich itself does) sidesteps tuning. ANN adds build/update complexity that nothing below ~1M vectors needs. |
| **D24** | Map data path | Capture coordinates live **on `AssetStub`** (two `Float`s, `.nan` for absent) rather than being fetched per asset: filtering by map region is then an in-memory scan over the timeline index. Remote coordinates are promoted from `exif_json` into `latitude`/`longitude` columns on `remote_assets`. Boot cache goes to format v2. | Filtering must keep up with a pan, which rules out a query per map move. Measured first (§20.1): reading `PHAsset.location` during enumeration costs nothing, and 88 % of a real library carries coordinates — the two facts that made carrying them in the stub viable. `Float` gives ~1 m resolution, far finer than a dot needs, and `.nan` encodes absence without a tag byte. Alternative rejected: a separate lazily-populated location table, which is the shape M10's embeddings need but is pure overhead when the source data is already free to read.
| **D25** | Text in photos (Live Text) | **VisionKit `ImageAnalyzer` + `ImageAnalysisInteraction`** on the viewer's zooming image view. Analysis runs on-device, only for the page the user has settled on, from the first full-quality rendition (the screen-sized preview, normally). VisionKit's own corner button is hidden; a `text.viewfinder` toolbar button appears when the photo has text and toggles highlight mode. Long-press selection works without it. | It is the system Live Text: OCR plus selection handles, Copy, Look Up, Translate and data detectors, with no dependency and no model to ship (D4/D13). Alternatives rejected: Vision `VNRecognizeTextRequest` (OCR only, so the selection UI would have to be rebuilt by hand; still the right tool for any future text *search*, §19.7), Google ML Kit (closed binary, CocoaPods only, no UI), Tesseract (poor on text in ordinary photos). Unsupported below A12, where the button never appears. |
---

## 4. High-Level Architecture

```
┌─────────────────────────────────────────────────────────────────┐
│                            UI Layer                             │
│  GridViewController   ViewerPagerController   SwiftUI screens   │
│  (UIKit, bridged)     (UIKit, bridged)        (Settings, Info)  │
└──────────┬───────────────────┬──────────────────────┬───────────┘
           │ snapshots         │ page data / images   │ view models
┌──────────▼───────────────────▼──────────────────────▼───────────┐
│                        Domain Services                          │
│   TimelineStore ── BootCache   ImageLoader   PhotoActionService │
│   (merge+bucket)  (D19)        (thumb/full)  (rotate / delete)  │
│   VideoPlaybackProvider                                         │
│                        SyncEngine  ─── BackupStatusStore        │
└──────┬──────────────────────┬──────────────────────┬────────────┘
       │                      │                      │
┌──────▼────────┐   ┌─────────▼──────────┐   ┌───────▼─────────┐
│ LocalLibrary  │   │ RemoteLibrary      │   │ Persistence     │
│ Service       │   │ Service            │   │ (GRDB store)    │
│ (PhotoKit)    │   │ (ImmichClient +    │   │ remote_assets,  │
│               │   │  metadata cache)   │   │ facet_links,    │
│               │   │                    │   │ backup_state    │
└───────────────┘   └────────┬───────────┘   └─────────────────┘
                             │
                      ┌──────▼───────┐
                      │ ImmichClient │  (pure HTTP, no storage)
                      │ AuthSession  │  (Keychain token)
                      └──────────────┘
```

**Dependency rule:** UI → Domain Services → (LocalLibraryService | RemoteLibraryService | Persistence). Nothing below the domain layer imports UIKit/SwiftUI (AVFoundation is permitted in `VideoPlaybackProvider` and the M9 video rotator). `ImmichClient` is a dumb typed HTTP client with zero storage, trivially testable with a stubbed `URLProtocol`.

All services are created once in `AppEnvironment` (a plain composition-root class) and injected down — no singletons except the PhotoKit and URLSession system objects they wrap. **`AppEnvironment` construction must be near-free (D19): no I/O, no PhotoKit, no DB open in initializers** — every service opens its resources lazily on first use or in the post-first-frame startup sequence.

---

## 5. Project / Code Structure

Single Xcode app target plus a test target. SPM dependency: GRDB.

```
BiscuitTin/
├── App/
│   ├── BiscuitTinApp.swift          # @main SwiftUI App; owns AppEnvironment
│   ├── AppEnvironment.swift        # Composition root; zero-I/O init (D19)
│   ├── StartupSequencer.swift      # staged post-first-frame init order (D19)
│   └── RootView.swift              # Hosts GridScreen; injects environment
│
├── Domain/
│   ├── Models/
│   │   ├── Asset.swift             # Asset, AssetStub, AssetFacet, AssetID, MediaKind
│   │   ├── TimelineSnapshot.swift  # Snapshot, Bucket, Grouping enum
│   │   ├── AssetMetadata.swift     # Unified metadata for the Info sheet
│   │   └── BackupState.swift       # Per-asset backup status + counts
│   ├── TimelineStore.swift         # actor: merge, bucket, incremental apply, publish
│   ├── TimelineIndex.swift         # pure sorted-index value type (testable D20 invariant)
│   ├── BootCache.swift             # binary stub-index serialization (D19)
│   ├── ImageLoader.swift           # actor: unified thumb/full-image loading
│   ├── VideoPlaybackProvider.swift # AVPlayerItem for local or remote videos
│   ├── PhotoActionService.swift    # rotate/delete orchestration across facets
│   ├── Rotation/
│   │   ├── AssetRotator.swift      # protocol + MediaKind dispatch (D10)
│   │   ├── ImageRotator.swift      # v1: Core Image pixel rotation
│   │   ├── VideoRotator.swift      # M9: lossless AVMutableMovie transform remux
│   │   └── LivePhotoRotator.swift  # M9: PHLivePhotoEditingContext
│   ├── Editing/
│   │   ├── EditRecipe.swift        # crop, straighten, turns: instructions and geometry
│   │   ├── ColorAdjustments.swift  # sliders, as one function of colour; Auto
│   │   ├── EditRenderer.swift      # recipe → pixels (Core Image)
│   │   ├── PhotoEditService.swift  # opens a photo for editing, saves the result
│   │   ├── CopySettings.swift      # resize options, size arithmetic, byte-limit search
│   │   ├── ImageCopyRenderer.swift # scales and encodes a copy from a temporary file
│   │   └── PhotoCopyService.swift  # fetches the source, saves copies as new photos
│   └── MetadataService.swift       # builds AssetMetadata for Info sheet
│
├── Local/
│   ├── LocalLibraryService.swift   # PhotoKit fetch, change observation, auth
│   ├── PHAssetResolver.swift       # batched, bounded-LRU AssetStub → PHAsset lookup
│   ├── LocalAssetEditor.swift      # applies rotator output via PHContentEditing
│   └── LocalAssetExporter.swift    # original data + streaming SHA-1 for upload
│
├── Remote/
│   ├── ImmichClient.swift          # typed endpoints, auth header injection
│   ├── ImmichModels.swift          # Codable DTOs mirroring Immich OpenAPI (v3.1.0)
│   ├── ImmichAuthSession.swift     # login/logout, token in Keychain, /about check
│   ├── RemoteLibraryService.swift  # full/delta metadata sync into GRDB
│   └── RemoteThumbnailCache.swift  # disk LRU + NSCache for remote images
│
├── Persistence/
│   ├── AppDatabase.swift           # GRDB setup, migrations, lazy open
│   ├── RemoteAssetRecord.swift     # remote_assets table
│   ├── FacetLinkRecord.swift       # facet_links table (checksum joins)
│   └── BackupStateRecord.swift     # backup_state table + counters
│
├── Sync/
│   ├── SyncEngine.swift            # queue orchestration, scope, bg task scheduling
│   ├── UploadTask.swift            # one asset's upload lifecycle
│   ├── ChecksumStore.swift         # cached SHA-1 per local asset
│   └── BackupStatusStore.swift     # publishes "N not backed up" to UI
│
├── UI/
│   ├── Grid/
│   │   ├── GridScreen.swift            # SwiftUI wrapper + nav/toolbar/menu
│   │   ├── GridViewController.swift    # UICollectionView, diffable data source
│   │   ├── GridLayoutProvider.swift    # compositional layout; N columns
│   │   ├── PinchColumnsController.swift# pinch gesture → column count
│   │   ├── SelectionController.swift   # long-press multi-select state
│   │   ├── AssetCell.swift             # thumbnail cell (+selection badge, cloud glyph, video duration)
│   │   ├── BucketHeaderView.swift      # "Tue 12 Aug 2026" section header
│   │   └── SelectionToolbar.swift      # bottom bar in multi-select mode
│   ├── Viewer/
│   │   ├── ViewerScreen.swift          # UIViewControllerRepresentable wrapper
│   │   ├── ViewerPagerController.swift # horizontal paging between assets
│   │   ├── ZoomablePhotoView.swift     # per-page scroll/zoom image view (images)
│   │   ├── VideoPlayerPageView.swift   # per-page AVPlayerLayer view (videos)
│   │   ├── ViewerToolbar.swift         # gradient bottom bar (UIKit)
│   │   ├── ViewerTransition.swift      # zoom present + interactive swipe-down dismiss
│   │   └── ViewerState.swift           # current index, chrome visibility
│   ├── Info/
│   │   ├── InfoSheet.swift             # SwiftUI content (map, camera, file rows)
│   │   ├── InfoPanel.swift             # drag-driven panel and its geometry
│   │   └── InfoViewModel.swift
│   ├── Editor/
│   │   ├── PhotoEditorController.swift # Edit screen: preview, compare, Share / Save Copy
│   │   ├── EditModel.swift             # state of Crop and Adjust, preview renderer
│   │   ├── CropView.swift              # photo behind a draggable frame
│   │   ├── EditPanels.swift            # Crop and Adjust controls
│   │   ├── RulerSlider.swift           # scrolling ruler
│   │   ├── ResizePanel.swift           # SwiftUI controls
│   │   └── ResizeModel.swift
│   ├── Settings/
│   │   ├── SettingsScreen.swift        # SwiftUI form (incl. sync scope, M8 free-up-space)
│   │   └── SettingsViewModel.swift     # validate URL, login, sync toggle & scope
│   └── Shared/
│       ├── Toast.swift                 # transient error/partial-success notices
│       └── ConfirmationDialogs.swift
│
├── Support/
│   ├── Keychain.swift              # minimal Keychain wrapper
│   ├── DiskCache.swift             # generic LRU disk cache
│   ├── Signposts.swift             # os_signpost helpers for §14 budgets
│   └── Log.swift                   # os.Logger categories
│
└── BiscuitTinTests/
    ├── TimelineStoreTests.swift    # merge + bucketing + incremental apply
    ├── BootCacheTests.swift        # round-trip, corruption, version mismatch
    ├── ImmichClientTests.swift     # URLProtocol-stubbed endpoint tests
    ├── SyncEngineTests.swift       # dedup, retry, scope, state machine
    ├── ChecksumTests.swift
    └── Fixtures/                   # canned Immich JSON responses (v3.1.0 shapes)
```

---

## 6. Domain Model

### 6.1 Identity, media kinds, and facets

```swift
/// Stable app-level identity for one asset, regardless of where it lives.
/// Backed by whichever facet ID was seen first; stable across launches via facet_links.
struct AssetID: Hashable, Codable { let raw: String }

enum MediaKind: UInt8, Codable { case image, livePhoto, video }   // D3

enum AssetFacet: Hashable {
    case local(phLocalIdentifier: String)
    case remote(immichID: String)
}

/// Lightweight struct held in the in-memory timeline index (D6). Keep small —
/// it is also the boot-cache serialization unit (D19).
struct AssetStub: Hashable {
    let id: AssetID
    let captureDate: Date        // PHAsset.creationDate or Immich localDateTime
    let hasLocal: Bool
    let hasRemote: Bool
    let kind: MediaKind
    let durationSeconds: Float   // 0 for images / Live Photos
    let pixelWidth: Int32
    let pixelHeight: Int32
}

/// Fully resolved asset, materialized on demand (viewer, actions, info).
struct Asset {
    let id: AssetID
    let facets: [AssetFacet]     // 1 or 2 entries; local first if present
    let stub: AssetStub
}
```

`MediaKind` mapping — local: `PHAsset.mediaType` + `.mediaSubtypes.contains(.photoLive)`;
remote: `type` column + `live_photo_video_id IS NOT NULL`.

**Facet linking:** when `RemoteLibraryService` upserts a remote asset, and when
`ChecksumStore` computes a local asset's SHA-1, both write into `facet_links`
(`checksum → localIdentifier?, immichID?`). `TimelineStore` treats a linked pair as
one `AssetStub` with `hasLocal && hasRemote`. Secondary link: a remote asset whose
`(deviceId, deviceAssetId)` equals this device's ID + a local `localIdentifier`
(that's what our own uploads set, so our uploads link immediately without waiting
for a checksum pass).

### 6.2 Timeline

```swift
enum Grouping: String, CaseIterable { case day, week, month }

struct TimelineSnapshot {
    let grouping: Grouping
    let buckets: [Bucket]                 // ordered newest-first
    let totalCount: Int
    let provenance: Provenance            // .bootCache | .live  (grid may show a
                                          // subtle sync spinner while .bootCache)
    struct Bucket: Identifiable {
        let id: String                    // e.g. "2026-08-18", "2026-W33", "2026-08"
        let title: String                 // localized: "Today", "Aug 12–18", "August 2026"
        let items: [AssetStub]            // newest-first within bucket
    }
}
```

Snapshots are value types; the grid diffs them via `UICollectionViewDiffableDataSource<String, AssetID>`.

### 6.3 Metadata (Info sheet)

```swift
struct AssetMetadata {
    var fileName: String?
    var captureDate: Date?
    var pixelSize: CGSize?
    var fileSizeBytes: Int64?
    var durationSeconds: Double?         // videos only
    var cameraMake: String?, cameraModel: String?, lensModel: String?
    var fNumber: Double?, exposureSeconds: Double?, iso: Int?, focalLengthMM: Double?
    var location: CLLocationCoordinate2D?
    var placeName: String?               // reverse-geocoded (local) or Immich city/state
    var sources: [SourceBadge]           // "On this iPhone", "On Immich (server name)"
}
```

Local: `PHAsset` fields + EXIF from `PHContentEditingInput` → `CIImage.properties`
(for videos: `AVAsset` metadata). Remote: `exifInfo` from the cached Immich record.
If both facets exist, local wins per-field with remote filling gaps.

---

## 7. Immich Integration

### 7.1 `ImmichClient` (pure HTTP)

```swift
actor ImmichClient {
    init(baseURL: URL, tokenProvider: @Sendable () async -> String?)

    // Auth & server
    func login(email: String, password: String) async throws -> LoginResponse   // POST /api/auth/login
    func serverAbout() async throws -> ServerAbout                              // GET  /api/server/about
    func me() async throws -> UserDTO                                           // GET  /api/users/me

    // Metadata
    func searchAssets(_ req: MetadataSearchRequest) async throws -> SearchPage  // POST /api/search/metadata
    func assetInfo(id: String) async throws -> AssetResponseDTO                 // GET  /api/assets/{id}

    // Sync (D9) — what RemoteLibraryService.syncStream actually drives; searchAssets above is
    // no longer on the sync path (kept as a general-purpose, independently-tested primitive).
    func syncStream(types: [SyncRequestType], reset: Bool) async throws
        -> AsyncThrowingStream<[Data], Error>                                   // POST /api/sync/stream (NDJSON lines, as they download)
    func syncAck(_ acks: [String]) async throws                                 // POST /api/sync/ack

    // Binary
    func thumbnailData(id: String, size: ThumbnailSize) async throws -> Data    // GET  /api/assets/{id}/thumbnail?size=
    func originalData(id: String) async throws -> (Data, filename: String)      // GET  /api/assets/{id}/original
    /// Authenticated streaming URL request for AVPlayer (see §10.1).
    func videoPlaybackRequest(id: String) throws -> URLRequest                  // GET  /api/assets/{id}/video/playback

    // Mutations
    func bulkUploadCheck(_ items: [(id: String, checksumHex: String)])
        async throws -> [UploadCheckResult]                                     // POST /api/assets/bulk-upload-check
    func makeUploadRequest(for upload: AssetUpload) throws -> (URLRequest, fileURL: URL)
        // POST /api/assets — multipart; returned request is handed to the
        // *background* URLSession by SyncEngine (client doesn't execute it)
    func replaceOriginal(id: String, fileURL: URL, upload: AssetUpload)
        async throws -> AssetResponseDTO                                        // PUT /api/assets/{id}/original
    func deleteAssets(ids: [String], force: Bool) async throws                  // DELETE /api/assets
}
```

Notes for implementers:
- All non-auth calls send `Authorization: Bearer <token>`; a 401 triggers a single
  token-refresh-by-relogin **prompt** (we don't store the password, so 401 →
  "Session expired, sign in again" state surfaced in Settings and a banner on the grid).
- Every method is `async`, runs on the actor (never the main thread), takes an
  implicit cancellation path (`Task.cancel`), and has an explicit `URLRequest`
  timeout (10 s metadata, 60 s binary). Callers must treat all of them as
  cancellable background work (§14 P5).
- Upload multipart fields: `assetData` (file part), `deviceAssetId`
  (= PHAsset localIdentifier), `deviceId` (stable per-install UUID),
  `fileCreatedAt`, `fileModifiedAt`, `filename`; header `x-immich-checksum: <sha1 hex>`.
  Response distinguishes `created` vs `duplicate` — both count as backed up.
  Same endpoint and fields for images and videos.
- **Validate every path/field against the v3.1.0 OpenAPI spec (D8) before
  implementation**; the spec is served by Immich itself at `/api/docs`.

### 7.2 `RemoteLibraryService` (sync of *metadata*, not files)

```swift
actor RemoteLibraryService {
    var isConfigured: Bool                              // has base URL + token
    func syncStream(reset: Bool,                        // sync/stream, applied + acked in chunks (D9)
                    progress: ((SyncProgress) -> Void)?) async throws
    var changes: AsyncStream<Void>                       // a batch committed → TimelineStore re-merges

    // Pending-edit retry queue (D22)
    func enqueuePendingRotation(localIdentifier: String?, immichID: String,
                                mediaKind: MediaKind, clockwise: Bool) async throws
    func retryPendingEdits() async                       // drains pending_edits; called after a
                                                          // successful syncStream and from
                                                          // SyncEngine's background task
}
```

`reset: true` on first sign-in (replays the whole library); `reset: false` everywhere else — app
foreground (after first frame, per D19), Settings "Refresh Now", and pull-to-refresh on the grid.
The cursor lives server-side against the access token; the only local state is `last_synced_at`
in the kv table, kept purely for the Settings display. Upserts and hard-delete events arrive in
the same call, so there is no separate reconciliation step to schedule.

### 7.3 GRDB schema

```sql
CREATE TABLE remote_assets (
  immich_id TEXT PRIMARY KEY,
  checksum_hex TEXT NOT NULL,
  device_asset_id TEXT, device_id TEXT,
  type TEXT NOT NULL,                            -- IMAGE | VIDEO
  live_photo_video_id TEXT,                      -- non-null ⇒ Live Photo still (D3)
  duration_seconds REAL NOT NULL DEFAULT 0,
  file_name TEXT, capture_at REAL NOT NULL,      -- localDateTime as epoch
  width INTEGER, height INTEGER,
  is_trashed INTEGER NOT NULL DEFAULT 0,
  exif_json TEXT,                                -- raw exifInfo blob for Info sheet
  updated_at REAL NOT NULL
);
CREATE INDEX idx_remote_capture ON remote_assets(capture_at DESC);
CREATE INDEX idx_remote_checksum ON remote_assets(checksum_hex);

CREATE TABLE facet_links (
  checksum_hex TEXT PRIMARY KEY,
  local_identifier TEXT, immich_id TEXT
);
CREATE INDEX idx_links_local ON facet_links(local_identifier);

CREATE TABLE backup_state (
  local_identifier TEXT PRIMARY KEY,
  checksum_hex TEXT,
  state TEXT NOT NULL,        -- pending | uploading | uploaded | failed | ineligible | out_of_scope
  last_error TEXT, retry_count INTEGER NOT NULL DEFAULT 0,
  updated_at REAL NOT NULL,
  modified_at REAL,           -- PHAsset.modificationDate when the server's bytes were read (v7)
  next_attempt_at REAL NOT NULL DEFAULT 0   -- earliest retry of a failed row (v7)
);

CREATE TABLE pending_edits (  -- D22
  id INTEGER PRIMARY KEY, local_identifier TEXT, immich_id TEXT NOT NULL,
  edit_type TEXT NOT NULL, media_kind INTEGER NOT NULL, payload TEXT,
  retry_count INTEGER NOT NULL DEFAULT 0, last_error TEXT, updated_at REAL NOT NULL,
  next_attempt_at REAL NOT NULL DEFAULT 0,  -- (v7)
  uploaded_id TEXT, uploaded_checksum TEXT  -- replacement uploaded, old asset not yet retired (v7)
);

CREATE TABLE kv (key TEXT PRIMARY KEY, value TEXT);
-- keys: last_sync_cursor, device_id, sync_scope ("all" | "new_only"),
--       sync_scope_anchor (epoch; set when "new_only" chosen)
```

---

## 8. Local Library (PhotoKit)

```swift
@MainActor final class LocalLibraryService: NSObject, PHPhotoLibraryChangeObserver {
    var authorizationStatus: PHAuthorizationStatus
    func requestAccess() async -> PHAuthorizationStatus

    /// Images and videos (D3), sorted by creationDate desc. Returns lazy
    /// PHFetchResult; TimelineStore converts to AssetStubs off-main in batches.
    func fetchAllAssets() -> PHFetchResult<PHAsset>
    func asset(for localIdentifier: String) -> PHAsset?

    /// Emits PHChange objects. TimelineStore uses changeDetails(for:) to apply
    /// inserts/deletes/moves incrementally (D20) — new photos appear without
    /// a full re-enumeration.
    var changes: AsyncStream<PHChange>

    func delete(assets: [PHAsset]) async throws           // system confirmation appears
}

final class LocalAssetEditor {
    /// Applies a rotator's output (D10) via PHContentEditingInput/Output.
    /// adjustmentData: formatIdentifier "dev.biscuittin.rotate", version "1" for videos;
    /// photos and Live Photos save an edit recipe ("dev.biscuittin.edit", §13.5).
    func applyRotation(asset: PHAsset, clockwise: Bool, rotator: AssetRotator) async throws
}

final class LocalAssetExporter {
    /// Streams the primary PHAssetResource (photo or video) to a temp file,
    /// computing SHA-1 en route.
    func exportOriginal(asset: PHAsset) async throws -> (fileURL: URL, sha1Hex: String,
                                                         filename: String, created: Date?, modified: Date?)
}
```

### Rotation strategies (D10)

```swift
protocol AssetRotator {
    var supportedKind: MediaKind { get }
    /// Local side: produce the rotated rendition file for PHContentEditingOutput.
    func rotateLocal(input: PHContentEditingInput, clockwise: Bool) async throws -> URL
    /// Remote side: given the downloaded original, produce the replacement file.
    func rotateRemoteOriginal(fileURL: URL, clockwise: Bool) async throws -> URL
}
```

- **ImageRotator (v1):** Core Image `CGImagePropertyOrientation` transform,
  re-encode to the input's UTI (HEIC stays HEIC, JPEG stays JPEG, quality ≥ 0.9).
- **VideoRotator (M9):** lossless — open with `AVMutableMovie`, compose the 90°
  rotation into the video track's `preferredTransform`, write a remuxed copy
  (`writeHeader`/passthrough; no re-encode). Same file works for both the
  PhotoKit rendition and the Immich replacement, so multi-GB videos rotate in
  roughly file-copy time.
- **LivePhotoRotator (M9):** `PHLivePhotoEditingContext` with a frame processor
  applying the rotation — PhotoKit keeps the still and paired video consistent.
  Remote facet: the still is replaced like an image (the server-side paired video
  is refreshed by re-upload if the server copy has one; detail to confirm against
  the v3.1.0 spec during M9).

`PhotoActionService` dispatches by `stub.kind`; kinds with no registered rotator
(video/Live Photo until M9) are skipped and reported (see §11).

---

## 9. TimelineStore (the merge heart)

```swift
actor TimelineStore {
    init(local: LocalLibraryService, remoteDB: AppDatabase, bootCache: BootCache)

    /// UI subscribes once. First snapshot comes from the boot cache (D19),
    /// typically within ~100 ms of launch; subsequent snapshots are live.
    var snapshots: AsyncStream<TimelineSnapshot>

    func loadBootSnapshot() async                   // fast path; no PhotoKit/DB
    func startLive() async                          // full index build + observation (post-first-frame)

    func setGrouping(_ g: Grouping)                 // cheap: re-bucket existing index
    func applyChange(_ change: TimelineChange) async // incremental insert/remove/update (D20)
    func refresh() async                            // full re-index (reconciliation fallback)
    func asset(for id: AssetID) async -> Asset?     // materialize for viewer/actions
    func neighbors(of id: AssetID) async -> (prev: AssetID?, next: AssetID?)
}

/// Incremental mutations: from PHChange details, RemoteChangeBatch,
/// or optimistic UI (delete/rotate).
enum TimelineChange {
    case insert([AssetStub])
    case remove([AssetID])
    case update([AssetStub])          // e.g. facet gained/lost, rotation dims swap
}
```

**Full index build** (`startLive` / `refresh`, on the actor, off-main):
1. Enumerate `PHFetchResult` → stubs (`hasLocal = true`, `kind` per §6.1),
   collecting `localIdentifier`s.
2. Query `remote_assets WHERE is_trashed = 0` joined against `facet_links`:
   - linked to a seen local ID → mark that stub `hasRemote = true` (skip duplicate);
   - unlinked → new stub (`hasRemote = true` only).
3. Sort merged array by `captureDate` desc (PhotoKit result is pre-sorted; remote
   rows come sorted from SQL; do a linear merge, not a full re-sort).
4. Bucket per current `Grouping`; emit snapshot; write boot cache (debounced).

**Incremental path (the normal path, D20):** `PHChange` → `changeDetails(for:)`
inserts/removals/changes are converted to `TimelineChange` and applied by binary
search into the sorted index (O(log n) locate + O(k) splice) — a photo taken
while the app is open appears in the next runloop, not after a rebuild.
`RemoteChangeBatch` from delta sync applies the same way. Full `refresh()` runs
only on: authorization changes, reconciliation sweeps, or an incremental-apply
inconsistency (assert in debug, silent repair in release).

Boot cache writes: after each emitted snapshot, debounced 2 s, and on scene
background — serialization of 200k stubs is a single sequential write, ~10 MB.

---

## 10. Media Loading

### 10.1 ImageLoader and video playback

```swift
enum ImageVariant { case gridThumb(pointSize: CGSize, scale: CGFloat)  // grid cells
                    case viewerPreview                                  // ~screen size
                    case fullResolution }                               // zoom / rotate

actor ImageLoader {
    /// Yields progressively better images (e.g. degraded PhotoKit result, then final).
    /// For videos this returns poster/thumbnail images — playback is separate.
    func load(_ asset: AssetStub, variant: ImageVariant) -> AsyncStream<UIImage>
    func startPrefetch(_ stubs: [AssetStub], variant: ImageVariant)
    func cancelPrefetch(_ stubs: [AssetStub])
}

actor VideoPlaybackProvider {
    /// Local facet: PHImageManager.requestPlayerItem(forVideo:).
    /// Remote-only: AVURLAsset on the /video/playback endpoint, with the bearer
    /// token injected via AVURLAsset's HTTP header options.
    func playerItem(for asset: Asset) async throws -> AVPlayerItem
}
```

Routing: prefer the **local** facet when present (no network, PhotoKit cache).
Remote-only: `gridThumb` → `size=thumbnail`; `viewerPreview` → `size=preview`;
`fullResolution` → original download (also used by rotate). Immich serves
thumbnails for videos identically to images, so grid/viewer poster loading is
media-kind-agnostic. Remote responses go through `RemoteThumbnailCache` (memory
`NSCache` + `DiskCache` LRU keyed `immichID/variant`, 500 MB cap). The grid's
`UICollectionViewDataSourcePrefetching` calls map directly to
`startPrefetch`/`cancelPrefetch`; requests for cells that scroll off-screen are
cancelled (§14 P5). All decode happens inside the actor (ImageIO downsampling,
`kCGImageSourceThumbnailMaxPixelSize`); cells only ever receive ready-to-set
`UIImage`s.

---

## 11. PhotoActionService (rotate / delete)

Single entry point for both the viewer toolbar and multi-select toolbar; operates
on 1..n assets uniformly. **All mutations are optimistic (D20):** the timeline and
visible UI update immediately via `TimelineStore.applyChange`, the physical
operation runs in the background, and failures roll back with a toast.

```swift
struct ActionOutcome {
    let succeeded: [AssetID]
    let failures: [(AssetID, Error)]
    let skippedUnsupported: [AssetID]     // rotate: kinds with no rotator yet (D10)
}

actor PhotoActionService {
    func rotate(ids: [AssetID], clockwise: Bool) async -> ActionOutcome
    func delete(ids: [AssetID]) async -> ActionOutcome
    /// UI asks this first to decide which confirmation copy to show (D11).
    func deletePlan(ids: [AssetID]) async -> DeletePlan   // counts: localOnly/remoteOnly/both
    /// M8 (D18): candidates + byte estimate for "Free Up Space".
    func freeUpSpacePlan() async -> FreeUpSpacePlan
    func freeUpSpace(_ plan: FreeUpSpacePlan) async -> ActionOutcome
}
```

Per-asset rotate flow: dispatch to the `AssetRotator` for `stub.kind`; kinds
without a rotator (video/Live Photo until M9) go straight to
`skippedUnsupported` — the UI toast reads "N videos skipped" (copy updates in M9).
Local facet → `LocalAssetEditor.applyRotation`, then, if the asset is on the server,
`RemoteLibraryService.pushLocalRendition`: upload the local rendition, set the capture date
with its original UTC offset, trash the old asset, re-key the link and `backup_state` to the
new checksum. Remote-only facet → download original → `rotateRemoteOriginal` → the same
upload-and-retire replacement. Batch operations run with limited concurrency (2–3) and report
per-asset outcomes. On completion: `applyChange(.update(...))` with swapped
dimensions + thumbnail cache invalidation for affected IDs.

Delete flow (D11 — always both facets): after confirmations, emit
`applyChange(.remove(ids))` immediately (tiles disappear now); then local
deletions in **one** `PHPhotoLibrary.performChanges` call (single system prompt
for the whole batch — shown *before* the optimistic removal, since the user can
cancel it) and remote deletions in one `deleteAssets` call. Failures re-insert
the affected stubs.

Free-up-space flow (D18, M8): plan = all assets with `hasLocal && hasRemote`,
checksum-linked, `backup_state ∈ {uploaded}` or confirmed duplicate; estimate
bytes from PHAssetResource sizes. Execution deletes **local facets only** in one
batched PhotoKit call; timeline stubs lose `hasLocal` via `applyChange(.update)`.

---

## 12. SyncEngine (upload backup)

States per local asset (in `backup_state`): `pending → uploading → uploaded`,
with `failed`, `ineligible` and `out_of_scope` (excluded by the "new items only" scope — D17).

Retry rules (2026-11-15). Nothing is abandoned:
- A failure that is the item's fault marks it `failed` and sets `next_attempt_at` 1 minute
  ahead, doubling per failure up to 6 hours (`RetryPolicy`). After 5 failures it is shown as
  "failed" in Settings, and it is still retried.
- A failure that is not (no network, cancelled, server 5xx/408/429, expired sign-in) leaves
  it `pending` and counts nothing.
- A server that answers 5xx/408/429 to an upload pauses uploads for 30 seconds, doubling up
  to 15 minutes. Any upload that succeeds ends the pause, and so does a kick from outside
  (foreground, network change, Settings).
- `ineligible` now means only that the asset has no resource to upload or no longer exists.
- Back Up Now and turning backup on put `failed` and `ineligible` rows back to `pending`.
- A server copy found only in the server's trash (dedupe, or a `duplicate` upload response)
  is restored from the trash rather than counted as a backup; if that fails the row stays
  `pending`.
- Each enumeration compares an uploaded asset's `modificationDate` with `modified_at`. A
  linked asset that moved gets a pending edit (D22), whose push compares checksums and sends
  nothing when the bytes are unchanged; an uploaded asset with no known server copy goes back
  to `pending`.

```swift
enum SyncScope: Equatable { case all
                            case newOnly(anchor: Date) }   // D17

actor SyncEngine {
    var isEnabled: Bool { get }                     // mirrors the settings toggle
    var scope: SyncScope { get }
    func setEnabled(_ on: Bool, scope: SyncScope?) async  // scope required on first enable
    func upgradeScopeToAll() async                  // one-way (D17): re-enumerates out_of_scope → pending
    func kick() async                               // evaluate queue now (foreground)
    func handleBackgroundTask(_ task: BGProcessingTask) async
    func handleBackgroundSessionEvents(identifier: String) async  // from AppDelegate hook
}

@MainActor final class BackupStatusStore: ObservableObject {
    @Published var remainingCount: Int              // grid indicator (req. 14)
    @Published var isActivelyUploading: Bool
}
```

Pipeline when enabled:
1. **Enumerate**: local assets (photos **and** videos) not `uploaded` in
   `backup_state` → ensure rows exist. Scope check (D17): under
   `.newOnly(anchor)`, assets with `creationDate < anchor` get `out_of_scope`;
   everything else `pending`. `upgradeScopeToAll()` flips all `out_of_scope` rows
   to `pending` and kicks the queue.
2. **Checksum**: compute missing SHA-1s (streaming, low-priority queue) → `ChecksumStore` + `facet_links`.
3. **Dedup**: batch `bulk-upload-check`; server-side duplicates → mark `uploaded`, link facets. This makes first-run against an already-populated Immich cheap.
4. **Upload**: for `accept`ed assets, export original to temp file, build multipart request, hand to the **background URLSession**; on completion (incl. `duplicate` response) → `uploaded`, upsert the returned remote asset into `remote_assets`, link facets. Videos ride the same path — background URLSession handles multi-GB files; temp exports are cleaned up on task completion and orphans swept at launch.
5. **Publish**: recompute `remainingCount` = local assets minus `uploaded`/`ineligible`/`out_of_scope`.

Scheduling: foreground kick on app-active (deferred behind first frame, D19) +
library change; `BGProcessingTaskRequest` (id `dev.biscuittin.sync`,
`requiresNetworkConnectivity = true`, external power not required) and
`BGAppRefreshTaskRequest` (id `dev.biscuittin.refresh`, for short wakes that queue new
photos) re-submitted after each run; a completed upload refills the queue; Settings' "Back
Up Now" submits a `BGContinuedProcessingTaskRequest`
(id `com.davidsansome.biscuittin.backup-now`) that keeps running, with a system progress
UI, if the user leaves the app; leaving the app mid-run asks `beginBackgroundTask` for time
to finish handing the current item to the daemon. Uploads themselves run in a background
`URLSession` (`dev.biscuittin.uploads`, `BackgroundUploader`), at most 8 or 1 GB queued at
once. Wi-Fi-only is **not** a v1 setting (uploads respect Low Data Mode
via `allowsConstrainedNetworkAccess = false`). All engine work runs at
`.utility`/`.background` QoS — sync must never contend with scrolling.

The grid indicator (req. 14): a small pill in the nav bar — cloud icon + count when
`remainingCount > 0`, checkmark-cloud when 0 and sync enabled, hidden when sync
disabled. Tapping opens Settings. `out_of_scope` assets do **not** count as
"not backed up" — the user chose to exclude them.

---

## 13. UI Behavior Specs

### 13.1 Grid screen
- `UICollectionView` + compositional layout: `columns` items per row, square cells,
  2 pt gutters, section headers pinned = false. Diffable data source keyed by `AssetID`.
- **Grouping menu** (req. 3): nav-bar button → `UIMenu` (Day ✓ / Week / Month) →
  `TimelineStore.setGrouping`. Persisted in `UserDefaults`.
- **Pinch zoom** (req. 4): `UIPinchGestureRecognizer` on the collection view.
  `PinchColumnsController` accumulates scale; crossing ×1.3 thresholds steps
  `columns` within **1…8** (default 3). On step: build new layout, animate via
  `setCollectionViewLayout(_:animated:)`, keeping the cell nearest the pinch
  centroid stable (scroll compensation). Column count persisted.
- **Cell badges**: videos show a duration label ("0:42") bottom-right over a small
  gradient scrim; remote-only assets show a cloud glyph top-right; selection mode
  shows a check overlay.
- **Multi-select** (req. 11): long-press enters selection mode with the pressed
  cell selected; tap toggles membership; drag-select is out of scope. Nav bar shows
  "N selected" + Cancel; `SelectionToolbar` slides up with rotate L/R, delete
  (back/cancel exits mode). Rotate buttons stay enabled for mixed selections —
  unsupported kinds are skipped with a toast (D10); they disable only when the
  selection contains no rotatable assets. Actions call `PhotoActionService`;
  mode exits on completion.
- **Scroll performance budget**: cell configure must not decode on main; all decode
  in `ImageLoader`. Target: zero dropped frames at 120 Hz on recent hardware while
  flick-scrolling a cached region.

### 13.2 Viewer (reqs. 5–8)
- Presented full-screen with a custom **zoom transition** from the tapped cell
  (`ViewerTransition`). **The transition starts on the same runloop tick as the
  tap, using the already-decoded grid thumbnail as the placeholder** — the
  full-quality image upgrades in place when ready (§14 P4). Fallback if cell
  off-screen: crossfade.
- Horizontal paging across the **flattened timeline order** (bucket boundaries are
  invisible here). Pager keeps 3 live pages (prev/current/next). Image pages are
  `ZoomablePhotoView` (UIScrollView, min zoom aspect-fit, max 4× aspect-fit **or
  the photo's own pixels at 1:1, whichever is larger**, double-tap to toggle);
  they show the grid thumbnail instantly, load `viewerPreview`, and upgrade to
  `fullResolution` when the user zooms past 1×. The upgrade carries the current
  magnification and centre across the swap, and waits for an in-flight pinch to
  end. Neighbor pages prefetch their previews.
- **Video pages** (`VideoPlayerPageView`): show the poster frame instantly, attach
  an `AVPlayer` from `VideoPlaybackProvider`, and autoplay when the page becomes
  current; pause and reset when paged away. Center play/pause button appears with
  the chrome, but fades out as soon as playback starts (autoplay included) and
  returns on the next tap, which leaves the chrome alone if it was already
  showing; a thin scrubber with elapsed/remaining time sits just above the
  toolbar (chrome-tied). Pinch zoom is disabled on video pages. Audio session
  category `.playback`, activated on first play. Player-item setup is async and
  never blocks the page swipe.
- **Swipe down to dismiss** (req. 6): pan gesture (only when at min zoom; videos
  pause on gesture start) drives an interactive dismissal — media tracks the
  finger with slight scale-down, background alpha follows progress; release past
  threshold/velocity → dismiss back into the grid cell (grid scrolls the target
  cell visible first if needed).
- **Swipe up for info**: an upward drag pulls the info panel (§13.3) up under the finger.
  Same conditions as the dismissal drag (min zoom, no Live Text selection or highlight).
  It also works when it starts on a toolbar button. There is no info button; VoiceOver
  gets a "Show info" action on Share.
- **Chrome toggle** (req. 7): single tap toggles `ViewerToolbar` + status bar (and
  the video controls, when on a video page). The toolbar is a bottom overlay with
  a `CAGradientLayer` background — clear at top → ~55 % black at bottom — content
  inset for the home indicator.
- **Toolbar layout** (req. 8): `[ back ]  ···spacer···  [ text.viewfinder ] [ rotate.left ] [ rotate.right ] [ slider.horizontal.3 ] [ trash ] [ square.and.arrow.up ]`
  (SF Symbols, white, 44 pt targets). Edit (`slider.horizontal.3`) opens §13.5; it is dimmed on
  videos, and stays available on partners' photos, where it can only make copies. Rotate buttons are disabled (dimmed) on
  pages whose kind has no rotator yet (video/Live Photo until M9).
- Delete from viewer: after confirmation (per D11 — deletes locally **and** on the
  server), advance to the next asset, or dismiss if it was the last one.
- Rotate from viewer: optimistic UI — rotate the displayed image immediately with
  a short animation, then run the real edit; on failure, revert + toast.
- **Live Text** (D25): once a photo page is current and has a full-quality
  rendition, VisionKit analyses it on-device. If it finds text, the
  `text.viewfinder` button appears; tapping it highlights selectable text.
  Long-press selects text either way, with the system Copy / Look Up / Translate
  menu. Paging away cancels an in-flight analysis and clears the selection. While
  text is selected, horizontal paging is disabled and a tap clears the selection
  rather than toggling the chrome. While text is selected or highlighted, the
  swipe-down dismissal and swipe-up info are off, so dragging a selection handle can't
  page, dismiss or open the panel.

### 13.3 Info sheet (req. 9)
Pulled up from the bottom of the viewer. Not a system sheet: UIKit cannot drive a sheet's
presentation from a drag that starts outside it, so `InfoPanelController` is a child of the
pager, positioned by `InfoPanelLayout`.

- One `progress` value (0 closed, 1 open) places everything, for drags and settles alike.
  The panel's edge follows the finger while the photo moves up; fully open, the photo is
  at the very top of the screen with the panel directly below it. Photos taller than half
  the screen shrink to half. Letting go settles open or closed, by position and speed.
- Closes by dragging down (on the photo, the header, or the list when it is at its top),
  tapping the photo, or Done. Paging, zooming and playback controls are off while it is up.
- Sections: **File** (filename, date/time, resolution, size, duration for videos),
  **Camera** (make/model/lens, ƒ, shutter, ISO, focal length — hidden if empty),
  **Location** (non-interactive `Map` + place name; hidden if none), **Availability**
  (source badges + backup state).
- **No rows appear while it moves.** `InfoViewModel` reads everything held on the device when
  a page becomes current, without using the network. Slower data (EXIF of an original that is
  only in iCloud, the place name) is requested when the panel is pulled up, and applied only
  while it is at rest. The place row is always present and is filled in when the name arrives.

### 13.4 Settings (req. 13)
SwiftUI form:
- **Server**: signed out, a single "Connect to Immich" row (or "Sign In Again" when the
  session has expired) that opens the sign-in flow below. Signed in, an account card
  (email, host, server version) with Sign Out.
- **Sign-in flow** (`UI/Settings/SignIn/`): full screen, optional throughout ("Not Now" on
  every page before sign-in completes).
  1. **Server.** One field accepting a hostname, IP or URL. `ImmichServerProbe` tries HTTPS,
     HTTP, and HTTP on :2283 concurrently, follows `/.well-known/immich`, and checks
     `server/ping`, `server/version` (D8 gate, ≥ v3.0), `server/features` and
     `server/config` — all unauthenticated — as the user types. Errors are specific
     ("not an Immich server", "server too old") and shown in place. The D14 plain-HTTP
     warning appears here, with the button relabelled "Connect Anyway".
  2. **Credentials**, shaped by `server/features`: email + password when `passwordLogin`,
     an OAuth button (labelled with `oauthButtonText`) when `oauth`, and an API-key
     alternative always. When the admin sets `oauthAutoLaunch`, Continue on page 1 goes
     straight to the provider.
  3. **Backup scope** (D17) as cards: all (with the local item count), new only, or just
     browse. Skipped when a scope was already chosen (e.g. re-signing in after expiry).
  Sign-in stores the credential, then the initial `syncStream(reset: true)` runs in the
  settings model with a progress row; the rest of the app stays fully usable meanwhile. The row
  counts the user's own items and, separately, items partners share (§22), which arrive in the
  same download and can be far more numerous.
- **Sync**: toggle (req. 14) — first enable without a chosen scope re-asks the
  scope question. Below the toggle: a scope row showing "All items" or
  "New items only (since 18 Aug 2026)" with an **Upgrade to all items** button
  (one-way, D17, with a confirmation stating roughly how many older items will be
  queued). Shows remaining count + last-sync time.
- **Free Up Space** (M8, D18): row showing reclaimable estimate ("12.4 GB in 3,412
  items backed up to Immich"); tap → confirmation → batched local delete.
- Sign Out: clears token, disables sync, and wipes the remote cache tables +
  thumbnail disk cache — a server asset cannot be opened without a credential, so it
  is not shown (Implementation Log, 2026-09-27). Assets with a local copy stay. A
  separate "Remove server data" button does the same and also forgets the server URL.

### 13.5 Edit screen
Opened from the viewer's Edit button. Three tools, Crop, Adjust and Resize, are tabs of a
standalone `UITabBar`: the photo stays put and only the controls change, which a tab bar
controller with its separate pages would not give. Crop and Adjust save to the photo with Done;
Resize never does. An edit carries over between tabs whether or not it is saved, so a crop can be
shared small without touching the photo. Cancel asks first if there is anything to lose.

**One recipe.** `EditRecipe` holds the flip, quarter turns, straighten angle, crop (fractions of
the turned photo) and `ColorAdjustments`. `EditRenderer` applies it with Core Image, at any size,
for the previews, for saving, for each frame of a Live Photo and for Resize, so they all agree.

**Saving.**
- The recipe is stored in PhotoKit's adjustment data (`SavedEdit`). Reopening Edit gets the
  untouched original plus the recipe, so sliders are where they were left and nothing is
  re-encoded twice. Resetting everything reverts the asset to its original.
- **PhotoKit keeps only the first original and the latest result.** A recipe made on top of
  another app's edit can never be replayed, so it is marked `startsFromOriginal: false` and later
  edits start from the photo as it looks.
- The viewer's rotate buttons add to a saved recipe rather than flattening it.
- The server's copy is then replaced with the new rendition in the background, through the same
  path and retry queue as rotation (D22).
- Photos that are only on the server, or that iOS won't let the app change, have no original on
  the device to go back to. Done saves a new photo, and the screen says so when it opens. For a
  server-only Live Photo that new photo is a still; the original keeps its motion.
- A partner's photo (§22) opens on Resize alone, with no tab bar.

**Crop**: drag the frame's edges and corners, pinch or drag the photo behind it. The frame always
comes to rest centred. Straightening shrinks the crop just enough to avoid blank corners, and
turning back restores it.

**Adjust**: Auto, exposure, highlights, shadows, contrast, saturation, warmth and tint share one
ruler. They are a single function of colour (`ColorAdjustments.apply`), evaluated into a lookup
table for the GPU. Auto only moves the sliders, so what it did can be seen and changed.

**Resize** makes a smaller copy, for uploading to a site with a size limit for example.
- **The original cannot be overwritten.** The top bar has Share and Save Copy where another
  tool has Done. The renderer works on a private temporary export, and `PhotoCopyService` only
  ever creates assets. A saved copy is dated like its original, so they sit together, and is
  backed up like any new photo.
- **The preview is the real file**, decoded again after encoding, so it shows the actual
  compression at the actual size. Pinch to inspect; hold to see the original in the same
  framing. Rendering runs one at a time and always ends on the newest settings, so the preview
  follows a slider drag.
- **Size**: common long edges up to the original, or a typed width and/or height. Never enlarges.
- **Format**: JPEG (default, because every site accepts it), HEIC, PNG. ImageIO offers one
  quality value for JPEG and HEIC and none for PNG. The two scales are not equivalent, so each
  is remembered separately.
- **Keep file under**: takes the highest quality from 40 to 95 that fits, and reduces the
  resolution only when 40 is still too big. Limits are decimal (1 MB = 1,000,000 bytes), which
  also satisfies a site that counts 1,048,576.
- **Remove location** is on every time the screen opens; turning it off applies to that photo
  only. It drops GPS and IPTC, which can name a place in words. Other metadata is copied from
  an allow-list (EXIF without the maker note, TIFF), since the rest describes the original.
- Transparent images become white in JPEG. HDR gain maps are not carried over, here or by any
  other edit, rotation included.
- Live Photos produce a still. Videos are not supported.
- Every control is present from the first frame, sized from the timeline's own dimensions.

---

## 14. Performance & Responsiveness Contract (D19, D20)

Non-negotiable rules for every implementing agent. PR-blocking, not aspirational.

- **P1 — Instant startup.** First grid frame < 300 ms cold launch on mid-range
  hardware. The launch path is: render boot-cache snapshot (D19) → first frame →
  `StartupSequencer` then starts, in order: PhotoKit auth check + live index,
  delta sync, `SyncEngine`. Nothing heavier than reading the boot-cache file may
  run before the first frame; `AppEnvironment` init performs zero I/O.
- **P2 — New photos appear instantly.** Library and sync changes flow through
  `TimelineStore.applyChange` (incremental splice), never a full rebuild. A photo
  captured while the app is open must be visible in the grid within one second,
  perceived as immediate. Full `refresh()` is reserved for reconciliation.
- **P3 — The main thread never blocks.** No synchronous disk I/O, DB access,
  checksum, or image decode on the main thread — ever. All decoding happens in
  `ImageLoader` with pre-downsampled output. Watchdog: os_signpost intervals
  around snapshot apply, cell configure, and transition start; any main-thread
  hang > 250 ms in Instruments is a bug.
- **P4 — Every interaction responds on the same runloop tick.** Tap, pinch, swipe,
  and button handlers contain **no `await` before their first visible effect**.
  Where the real work is slow, show the effect optimistically (§11) or show the
  cached/placeholder rendition immediately (viewer transition, info sheet) and
  upgrade in place. Rollback + toast on failure, never a spinner-first flow.
- **P5 — Network is always background, always cancellable.** All requests run off
  the main actor with explicit timeouts; scroll-away cancels image requests;
  page-away cancels preview/original loads; leaving settings cancels validation.
  No user-visible UI state may be *gated* on a network response except where the
  data literally is the feature (sign-in result, remote-only original) — and
  those show progress inline while the rest of the app stays interactive.
- **P6 — Background work yields to the UI.** Sync, checksumming, boot-cache
  writes, and reconciliation run at `.utility` or lower QoS and pause/coalesce
  while the user is actively scrolling (observe `UITrackingRunLoopMode` /
  scroll-state from the grid).
- **P7 — Measured, not assumed.** `Signposts.swift` defines named intervals
  (`launch-to-first-frame`, `snapshot-apply`, `photo-visible-latency`,
  `tap-to-transition`). M7 includes an Instruments pass on a 50k+ asset library
  on a mid-range device verifying: P1 budget, 120 Hz scroll without dropped
  frames in cached regions, and photo-capture-to-grid latency.

- **P8 — Search feels instant and indexing is invisible.** Query-to-ranked-results
  < 150 ms on a 10k-asset library (text encode + scan + snapshot apply). Live
  search re-runs per keystroke, debounced 250 ms, previous query cancelled. All
  encoding — image and text — happens off the main thread; the image encoder is
  resident only while an indexing batch runs; indexing obeys P6 (yields to
  scrolling, `.utility` QoS) and must never drop grid frames.
---

## 15. Cross-Cutting Concerns

- **Errors**: every user-initiated action surfaces failure via toast with a short
  human message; sync failures are silent except the settings status row and parked
  `failed` states. Network errors from `ImmichClient` map to a small
  `ImmichError` enum (`unauthorized`, `unreachable`, `serverTooOld`, `http(status)`, `decoding`).
- **Offline**: `RemoteLibraryService` and `ImageLoader` fail soft — grid shows
  cached thumbs; uncached remote thumbs show a placeholder tile; remote-only
  videos can't play offline ("Server unreachable" overlay on the poster); actions
  on remote facets while offline fail with a toast. Queued instead: uploads, the server half of an
  edit (D22), and deletes, which are hidden at once and sent later (`deleted_assets`).
- **Info.plist / entitlements**: `NSPhotoLibraryUsageDescription`,
  `NSPhotoLibraryAddUsageDescription`, BackgroundModes (`processing`, background
  URLSession), `BGTaskSchedulerPermittedIdentifiers`, ATS per D14. (Reverse
  geocoding of EXIF coordinates needs no location permission.)
- **Privacy**: credentials only in memory during login; token in Keychain
  (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` so background sync can auth). No analytics.
- **Logging**: `os.Logger` categories: `timeline`, `immich`, `sync`, `ui`, `perf`.

---

## 16. Testing Strategy

| Layer | Approach |
|---|---|
| `TimelineStore` | Pure unit tests with synthetic stubs + in-memory GRDB; golden tests for day/week/month boundaries, DST, year rollover, duplicate linking, mixed media-kind ordering; **incremental-apply equivalence** (applyChange sequence ≡ full rebuild). |
| `BootCache` | Round-trip fidelity, corruption and version-mismatch fallback, large-index (200k) serialize/deserialize timing assertion. |
| `ImmichClient` | `URLProtocol` stub with fixture JSON from a real Immich v3.1.0 instance; asserts paths, headers (bearer, checksum), multipart shape, playback request headers, timeout/cancellation behavior. |
| `SyncEngine` | Fake client + in-memory DB; tests dedup short-circuit, retry/backoff, scope filtering + one-way upgrade (D17), checksum invalidation after rotate, count publication. |
| `PhotoActionService` / rotators | Fake editor/client; partial-failure outcomes + rollback; unsupported-kind skip; delete-plan classification; free-up-space candidate gating (D18). M9: VideoRotator asserts stream copy (no re-encode) and correct transform on fixture movies. |
| PhotoKit/AVFoundation-touching code | Thin, manually tested; keep logic out of these classes so the untested surface is minimal. |
| UI / performance | Light XCUITest smoke (launch, grid renders, open viewer, toggle chrome). §14 P7 budgets verified with Instruments in M7; signpost names are part of the contract so the measurement is repeatable. |

---

## 17. Implementation Milestones (for the implementing agents)

Each milestone leaves the app buildable and demoable. §14 applies from M1 — the
boot cache and incremental paths are foundations, not retrofits.

1. **M1 — Skeleton + local grid**: project setup, GRDB dep, `AppEnvironment`
   (zero-I/O init) + `StartupSequencer`, PhotoKit auth, `TimelineStore` with
   **boot cache and incremental apply from day one**, grid with day grouping +
   duration badges, grouping menu, pinch columns. *(reqs 1–4; P1–P3)*
2. **M2 — Viewer**: pager, zoomable image pages, video playback pages,
   thumbnail-first transitions, chrome toggle, gradient toolbar (buttons
   stubbed), info sheet with local metadata. *(reqs 5–9; P4)*
3. **M3 — Local actions**: `AssetRotator` protocol + `ImageRotator`, optimistic
   rotate/delete with rollback, viewer wiring, unsupported-kind skip. *(req 10)*
4. **M4 — Multi-select**: selection mode, toolbar, batch actions. *(req 11)*
5. **M5 — Immich read path**: settings screen, auth session, `ImmichClient`
   (validated against the v3.1.0 spec), metadata full/delta sync with
   incremental change batches, remote thumbs in grid/viewer via merged timeline,
   remote video playback, remote metadata in info sheet, remote delete. *(reqs 12–13; P5)*
6. **M6 — Upload sync**: checksum store, bulk-upload-check, background uploads
   (photos + videos), sync scope choice + one-way upgrade (D17), backup
   indicator, settings toggle. *(req 14; P6)*
7. **M7 — Remote rotate + hardening**: replace-original rotate, partial-failure
   UX, deletion reconciliation, offline polish, **Instruments pass against the
   §14 budgets on a 50k+ library** (P7).
8. **M8 — Free Up Space (D18)**: candidate plan + byte estimate, settings row,
   batched local-only delete of server-verified assets.
9. **M9 — Video & Live Photo rotation (D10)**: `VideoRotator` (lossless
   AVMutableMovie transform remux), `LivePhotoRotator`
   (`PHLivePhotoEditingContext`), remote replacement for both, enable rotate
   controls for all kinds, confirm Live Photo paired-video handling against the
   v3.1.0 spec.
10. **M10 — On-device search (D21–D23, §19)**: model fetch script + bundling,
    Swift CLIP tokenizer (unit-tested against reference vectors), embedding
    store, `SearchIndexer` background pass (local + remote-only assets),
    query engine, search UI on the grid. *(req 15; P8)*
11. **M11 — Map (D24, §20)**: coordinates on `AssetStub` (boot-cache format v2),
    coordinate columns on `remote_assets`, split map/grid screen with region
    filtering, two-stop drag handle. *(req 16)*

---

## 18. Resolved at Review

**2026-08-18, round 1:**
1. **Videos are in v1** → D3, §10.1, §13.2, M2/M6.
2. **Target Immich v3.1.0**; gate at ≥ v3.0 → D8. Implementers still validate
   endpoint shapes against the target server's `/api/docs`.
3. **Delete always deletes everywhere**; local-only deletion exists solely as the
   separate "Free Up Space" feature → D11, D18, M8.
4. **Sync scope chosen at sign-in** ("all" vs "new items only"), with a one-way
   upgrade to "all" later in Settings → D17, §12, §13.4.

**2026-08-18, round 2:**
5. **Video & Live Photo rotation wanted eventually** → rotation is a per-kind
   strategy behind `AssetRotator` from day one; `MediaKind` (not a bool) in the
   domain model and schema; video rotation will be lossless transform-remux;
   ships M9 → D3, D10, §8, M9.
6. **Performance is paramount** → boot cache + staged startup (D19), incremental
   timeline updates + optimistic mutations (D20), and the §14 responsiveness
   contract with measurable budgets (P1–P7), enforced from M1.

**2026-08-29:**
7. **Search added as requirement 15, and it must work offline** → on-device
   CLIP embedding + ranking, no server involvement (D21–D23, §19, M10, P8).
   The user's opening question — could we reuse Immich's search model or
   database? — is answered in §19.1: the API was probed and exposes results,
   never embeddings.

---

## 19. Search (M10)

Added 2026-08-29. Requirement 15: type a natural-language query ("dog on a
beach", "birthday cake") and get ranked matching photos — online or offline.

### 19.1 Why not the server's search?

Three architectures were considered. The first two were investigated against
the live v3.1.0 server before being rejected, not assumed away:

1. **Use `POST /api/search/smart`.** Verified working: the server runs a CLIP
   model (default `ViT-B-32__openai`) in its machine-learning container,
   embeds every uploaded asset into pgvector, and the endpoint returns a
   ranked page of assets for a text query. Rejected as the primary path:
   it needs the network, and it can only ever rank assets that have been
   uploaded — a local-only photo is invisible to it. Offline search is the
   requirement, not a nice-to-have (D12's offline-first stance applies).
2. **Download the server's model or embeddings.** The API was probed for any
   endpoint exposing embeddings or vectors: there is none — every search
   endpoint returns assets, and the pgvector table is internal to the server.
   Scraping Postgres directly is not a client surface, would break on server
   upgrades, couples us to whatever CLIP model the *server* happens to run
   (a user-configurable setting), and still misses local-only photos. The
   idea's one real attraction — reusing the server's per-asset compute —
   buys nothing here: embedding a photo on-device costs milliseconds, and we
   would still need the model locally to embed *queries* offline anyway.
3. **Embed everything on-device.** Chosen (D21). One code path, works
   offline, covers every asset in the merged timeline regardless of facet.
   The cost — bundling a ~110 MB model and a one-time indexing pass over the
   library — is bounded and measurable.

The server's smart search remains untouched and available; a future hybrid
(union of local and server results when online) is listed in §19.7.

### 19.2 Components

```
SearchIndexer (actor)      background pass: unembedded assets → CLIP image
                           encoder → EmbeddingStore. Obeys P6/P8.
EmbeddingStore             GRDB table + chunked scan cache (D23).
QueryEngine                tokenizer → CLIP text encoder → top-K scan.
CLIPTokenizer              Swift BPE, 77-token context, bundled vocab.
SearchViewController       UISearchController on the grid; results reuse
                           AssetCell and the flattened-viewer path.
```

All of it hangs off `AppEnvironment` like every other service; zero I/O at
init (D19). The indexer starts from `StartupSequencer` *after* delta sync and
`SyncEngine.kick()` — search is the lowest-priority background work.

### 19.3 Embedding store (D23)

```sql
CREATE TABLE clip_embedding (
  asset_id      TEXT PRIMARY KEY,   -- AssetID.raw ("L:…" or "R:…")
  model_version TEXT NOT NULL,      -- e.g. "mobileclip-s0-v1"
  vector        BLOB NOT NULL,      -- 512 × fp16, little-endian
  indexed_at    REAL NOT NULL
);
```

- **Keying by `AssetID.raw`** means a linked asset (local + remote facet) is
  embedded once, under whichever id the timeline shows it as. If Free Up
  Space (D18) later flips an asset to remote-only, its id changes from `L:`
  to `R:` — the old row is pruned and the asset re-embedded from the remote
  thumb on the next pass. Rare enough not to special-case.
- **Invalidation:** rotation and other content edits re-embed (CLIP is not
  rotation-invariant) — the indexer subscribes to the same reconfigured-ids
  signal the grid uses (§9). Deleted assets are pruned by the id-diff below.
  A `model_version` mismatch re-embeds lazily, oldest first.

### 19.4 Indexing pipeline

Each pass: take the current timeline index's id set, diff against
`clip_embedding` — inserts to embed, orphans to prune. The table is its own
checkpoint; there is no separate progress state to corrupt.

- **Source pixels, local facets:** `PHCachingImageManager` at 256 px
  aspect-fill — the same request shape the grid uses (D13), and media-kind
  agnostic: PhotoKit serves video posters and Live Photo stills through the
  identical call.
- **Source pixels, remote-only facets:** the cached grid `thumbnail` when
  present, else fetched via `RemoteImageFetcher` when online, else skipped —
  the id-diff naturally retries next pass.

**Measured model contract** (probed with `Tools/modelprobe.swift` against the
compiled packages — the authority is the model, not the docs):

| | input | output |
|---|---|---|
| `mobileclip_s0_image` | `image`: BGRA image **256×256** | `final_emb_1`: float32 `[1, 512]` |
| `mobileclip_s0_text` | `text`: int32 `[1, 77]` | `final_emb_1`: float32 `[1, 512]` |

Both models are **fixed batch-1** — there is no batch dimension to fill, so
"batching" means `MLBatchProvider` / `predictions(fromBatch:)` amortising the
per-call overhead, not a wider tensor. The 256 px source request in the
indexer matches the image encoder's native input exactly (an earlier draft of
this section said 224 px, which was wrong — MobileCLIP-S0 is a 256 px model).
- **Batching:** 32 images per `MLBatchProvider` call, `Task.yield()` between batches,
  `.utility` QoS, paused while the grid reports active scrolling (P6). The
  image encoder is loaded at batch-run start and released when the queue
  empties (P8) — it is the only part of the model with a meaningful resident
  footprint.
- **Big backlogs** (first index of an existing library): also registered as a
  second `BGProcessingTask` with `requiresExternalPower = true`, through the
  existing `BackgroundTaskRegistrar` (its register-before-launch rule
  applies — see AGENTS.md on the uncatchable `submit` crash).

Throughput target: ≥ 5 assets/s foreground without jank; a 10k library
finishes in well under an hour of cumulative foreground time, or one charge
session.

### 19.5 Query path

1. Tokenize (Swift BPE — unit-tested against reference token ids from the
   Python implementation, the same class of test as the rotation corners).
2. Text-encode via CoreML. The text encoder (~85 MB of the ~110 MB pair) is
   loaded when the search UI opens and released when it closes or on memory
   warning — not resident for the app's life.
3. Normalize; scan the store in chunks (4096 vectors: fp16 → fp32 convert +
   `vDSP` dot products), keep a running top-K heap, K = 200.
4. Map ids through the live timeline index — an embedding row whose asset
   has vanished mid-scan simply drops out.
5. Publish as a `TimelineSnapshot`-shaped result (one "Results" bucket) so
   the grid, cell, prefetch, and viewer paths are reused unchanged.

Scan cache: chunks are cached in memory up to 32 MB (≈ 32k assets); beyond
that the tail streams from SQLite each query. At the current 2.7k-asset
scale the whole matrix is 2.8 MB — one chunk.

### 19.6 UI

- Search icon in the grid nav bar → `UISearchController`; the results grid
  replaces the timeline in place, Cancel restores it (scroll position kept).
- Live search per keystroke, 250 ms debounce, in-flight query cancelled by
  the next (P8). No spinner-first flow: results update in place (P4).
- Tap opens the standard viewer over the *result* list (flattened order =
  rank order). Multi-select works in results like in the timeline.
- Queries never leave the device — worth a line in the Settings/about text,
  since users reasonably assume search means server round-trips.

### 19.7 Explicitly out of scope (futures)

- **OCR text-in-image search** (the server runs PP-OCRv5; an on-device
  equivalent is a separate model and pipeline).
- **Face/person search** (`buffalo_l` server-side; a much bigger feature).
- **Hybrid online union** with `search/smart` for sharper ranking when
  online — the one place the server API earns a role; needs rank fusion.
- **Metadata query grammar** ("june 2024 videos") — the scrubber and
  grouping cover date navigation for now.
- **ANN index** — revisit only if a real library pushes the brute-force scan
  past the P8 budget; the store schema does not change either way.

---

## 20. Map (M11)

Added 2026-08-29. Requirement 16: a map of where photos were taken, above a grid
filtered to whatever the map is showing.

### 20.1 Where coordinates live, and why (D24)

Filtering has to track a pan, so it must be an in-memory scan — a query per map
move would lag the gesture. That means a coordinate on every `AssetStub`, which
is only affordable if reading one is cheap. Measured on an iPhone 13 over 2,643
local assets before writing any of it:

| | |
|---|---|
| Enumeration, current properties | 8 ms |
| Same, plus `PHAsset.location` | 6 ms |
| Assets carrying coordinates | 2,329 of 2,643 (88 %) |

Reading location is free, so it goes in the stub: two `Float`s (~1 m resolution,
far finer than a dot needs) with `.nan` for absent, keeping the record flat and
tag-free. The boot cache is format **v2**; a v1 file is rejected rather than
misread, since the record grew by eight bytes and every field after the first
record would otherwise slide.

**The first version of that measurement was wrong**, and instructively so. Run as
control-then-variant, the *variant* came out 8× faster — an artefact of the first
pass paying PhotoKit's faulting cost for the whole library. The numbers above come
from a warm-up pass followed by alternating order, reporting both. A first-touch
cost attributed to whichever branch happens to run first is a general hazard when
benchmarking anything lazily faulted.

Remote coordinates are promoted out of `exif_json` into `latitude`/`longitude`
columns (migration `v3-remote-coordinates`, with a backfill so existing installs
populate without a re-sync). The timeline builds a stub per remote asset on every
rebuild; decoding a JSON blob per asset to reach two numbers would put that on a
hot path.

### 20.2 The split, and why the map is clipped rather than resized

Two stops only — bar centred, or raised to 10 % — snapping between them. Free
positioning shipped first and was disorienting in exactly the way that matters:
shrinking the map narrowed its visible region, which silently dropped photos from
the grid, so a gesture about *layout* changed *content*.

The fix is not arithmetic. The map is a **fixed-height view inside a clipping
container**; only the container changes height, and the map's region never moves.
Raising the bar reveals the middle strip of the same map.

The first attempt did try arithmetic — expand the visible rect back to the height
it would cover at the centred stop — and instrumenting the filter count is what
showed it was wrong:

```
mapH 82 | visibleH 19578784 -> filterH 97814006   150 photos
mapH 82 | visibleH  8630647 -> filterH 43118010     0 photos
```

Two region callbacks per drag: the first preserves zoom (so the correction worked),
and a second arrives with a completely different region, because **`MKMapView`
re-adjusts its own region after a resize**. The compensation was chasing a moving
target. Clipping makes the filter invariant by construction instead of by
correction. Verified after the change — 150 photos at both stops, 127 at both
after zooming in, with `mapH` constant at 408 throughout.

### 20.3 The grid half is the real grid

`GridViewController` gained a `Mode`: `.timeline` (home screen, owns the timeline
and its chrome) and `.map` (a panel driven entirely by `showExternalSnapshot`).
The map's lower half is therefore the same code as the home screen, so tiles,
prefetching, pinch columns, multi-select and the zoom transition into the viewer
all behave identically — because they *are* identical. `.map` suppresses the
search bar, date scrubber and navigation items, none of which belong in a panel
filtered by geography.

Region changes are coalesced (120 ms) rather than applied per callback, since a
pan fires them continuously and re-applying a diffable snapshot each time would
fight the gesture (§14 P4). The filter and the snapshot build run off the main
thread; only the reload is on it. Snapshots are applied with a reload rather than a
diff: consecutive regions share most of their photos but differ in *order*, and
animating a reorder of a few hundred tiles per pan is both costly and noisy.

Dots are plain red circles with `isEnabled = false` — a density display, not tap
targets. The grid below is how photos are opened.

There is **one dot per dot-sized cell of the screen, not one per photo**
(`PhotoDotIndex`). A dot drawn over another in the same spot adds nothing, so
the annotation count is bounded by screen area rather than library size. Each
dot sits at a real photo's location; cells are anchored to the map origin and
rounded to a power-of-two size, so a pan or a small zoom only adds and removes
dots at the edges. The grid still lists every photo in the region.

### 20.4 Not built

- **Clustering with counts.** Dots are thinned per screen cell (§20.3) but carry
  no count; a numbered cluster badge would be a change to the annotation layer
  alone.
- **Filtering to a dot.** Tapping a dot to isolate that photo was considered and
  dropped: dots overlap at any realistic zoom, so the tap target is ambiguous.
- **Coordinates for remote-only assets in the boot cache** are whatever the last
  sync wrote; an asset whose EXIF arrives later appears on the map after the next
  rebuild rather than immediately.

---

## 22. Partner sharing

Added 2026-10-04. Immich's partner sharing lets one user see another's whole library. Biscuit
Tin shows each partner's library on a screen of its own.

### 22.1 Where it lives

A **person button in the home grid's nav bar**, between the grouping menu and the map. It is
only there while someone shares with the user, so people without Immich, or without a
partner, never see it. With one partner it opens their library directly (`person` glyph).
With several it shows a "Shared with You" menu of names (`person.2`), which saves a list
screen that would hold nothing but those names. The library is **pushed** onto the home
navigation stack, so Back and the edge swipe return to the user's own photos.

Rejected:
- **A tab bar**, which would be a structural change for a feature many users never have.
- **A row in Settings**, because partners' photos are content, not configuration.
- **Merging partners into the main timeline** (Immich's `inTimeline` option). The request was
  a separate screen, and a merged timeline would have to keep partner photos out of delete,
  rotate, backup, Free Up Space and search. `partners.in_timeline` is stored, so this can be
  added later.

### 22.2 Data path: sync, not on-demand REST

Partner data comes through the same `sync/stream` call as the user's own library (D9), which
now also requests `AuthUsersV1`, `UsersV1`, `PartnersV1`, `PartnerAssetsV2` and
`PartnerAssetExifsV1`. The rows go into separate tables (`partner_assets`, `partners`,
`immich_users`; migration `v6-partner-sharing`). Everything that reads `remote_assets` is
about the user's own library, and with separate tables none of it has to filter partners out.

Fetching `timeline/buckets?userId=` when the screen opens was rejected, because it would gate
the screen on the network (§14 P5) and would not work offline. The sync path makes a partner's
library open instantly and stay browsable offline, as the user's own server photos do.

Details checked against the v3.2.4 server source (`sync.service.ts`):
- `PartnerV1` lines report shares in **both** directions. Only `sharedWithId == me` has a
  library to browse, so the user's own id is needed. It comes from the `AuthUserV1` line and
  is kept in `kv` (`auth_user_id`), because that line is acked and not sent again.
- When a share ends, the server sends only a `PartnerDeleteV1` line, with no per-asset deletes,
  so that line drops the partner's assets. If the partner shares again, the server backfills
  their library.
- A new partner's history arrives as `PartnerAssetBackfillV2` lines, with acks of the form
  `Type|createId|updateId`. A `SyncAckV1` line acked as
  `PartnerAssetBackfillV2|createId|complete` closes the backfill. The server keeps **one
  checkpoint per ack prefix**, not per line type, so `Immich.SyncAcks` keys acks by prefix.
  Keyed by line type, the mid-backfill ack and the completion ack would both be sent in
  dictionary order, and the backfill could replay on every sync.
- Sync endpoints refuse API keys (`Sync endpoints cannot be used with API keys`). This
  feature, like server sync generally, needs a password or OAuth sign-in.
- A partner's library can be far larger than the user's own, and it comes in the same
  download. Because the stream is applied in chunks as it arrives (D9), the partners button
  appears within seconds of sign-in and the library fills in behind it.

### 22.3 The screen is the real grid

As with the map (§20.3), the partner screen is a `GridViewController` with mode
`.partner(Partner)`. It subscribes to `PartnerLibrary.snapshots(of:grouping:)` instead of the
timeline, so the screen gets the same background snapshot building, prefetching, pinch
columns, date scrubber, pull-to-refresh and zoom transition. Partner-sharing changes are
posted as `RemoteLibraryService.partnersDidChangeNotification` rather than on `changes`, so a
partner sync never triggers a rebuild of the user's own timeline.

The screen is read-only: it has no multi-select, and the viewer (`Library.partner`) hides
rotate and delete. Share and Info still work. There is no search, because the CLIP index
covers only the user's own library. Cloud badges are hidden because every tile would carry
one.

### 22.4 Not built

- Partner photos in the main timeline (`inTimeline`), described in §22.1.
- Avatars. `UserV1` carries `hasProfileImage`, but the button and menu use SF Symbols.

**Not yet verified against a real server with a partner share.** The line shapes and ack
semantics come from the v3.2.4 OpenAPI spec and server source. The end-to-end run used
`Tools/mock_immich.py`, which was written for this change, so it cannot falsify its own
assumptions (AGENTS.md).

---

## 23. Live Photos

Added 2026-12-22. A Live Photo is a still and a short video sharing an Apple content identifier.
Immich stores two assets: the still, whose `livePhotoVideoId` names the video, and the video, with
`visibility: hidden`. Only the still reaches the timeline.

### 23.1 Backup and repair

Every Live Photo in the library has a row in `live_photo_motion` (`MotionQueue`), filled by the
library scan. Once a photo's still is on the server, its video goes through the same background
`URLSession` under the same mobile-data rule, uploaded hidden, then linked with
`PUT /api/assets/{still}`.

- **Still first, then video.** The official app sends the video first and names it in the still's
  upload. Doing it this way round means a photo is never held up by its video, and that photos
  backed up as stills by earlier versions are repaired by exactly the same path.
- **The link is always an explicit PUT.** The server ignores the form fields of an upload whose
  checksum it already has.
- `motion_id` is stored before linking, so an interruption there costs a request, not an upload.
- The server is asked before a video is exported: the official app may have paired it already.
- An owed video counts as an item waiting in the backup status, once its still is done.

### 23.2 Free Up Space

Checksums cover the still alone, so a Live Photo also needs its server copy to have a video before
the local one may be deleted. The reclaimable size includes the videos.

### 23.3 Rotation and edits

A replacement is a new server asset (D10), so it has to be given a video or it stops being a Live
Photo. `replaceRemoteFile` uploads the video first and names it in the still's upload, because the
old still is trashed straight after. For a photo on this device it is PhotoKit's rendered video;
for a server-only one the video is downloaded and its track transform turned, keeping the
timed-metadata track that marks the still's moment. A change to the video alone, such as a trim in
Photos, uploads and re-links only the video. Turning Live off in Photos drops it.

**The server can undo a pairing.** While reading metadata it pairs an asset with any other that
has the same content identifier, trashed ones included. An edit made on the device gets a new
identifier from PhotoKit, but a server-only rotation copies the old one, so the new still can be
given the unrotated video. `motion_replacements` remembers what each video superseded, and the
check after every sync links the right one again.

### 23.4 Viewer, grid and sharing

- Press and hold to play, or tap the Live badge, which VoiceOver can also reach. Nothing is
  fetched until then. Local photos use `PHLivePhotoView`; server ones, partners' included,
  stream the video over the still. The sound obeys the silent switch.
- A press on recognised text selects it as before (D25). Subject lifting is off for Live Photos,
  because it uses the same press.
- The grid shows the Live symbol at a tile's top left.
- The share sheet gives a `PHLivePhoto` to Save Image, Messages and AirDrop, and the still's file
  to everything else. A pair whose identifiers don't match, such as an Android motion photo's,
  is shared as a still.

### 23.5 Not built

- Bounce, Loop and Long Exposure, which only play their normal motion.
- A second local copy of a photo whose still is byte-identical to one already backed up gets no
  link of its own, so its video is not uploaded. Free Up Space never offers it.

---

## 21. Implementation Log

### Sync, data-loss and security fixes (2026-12-26)

From a full review of the app. Each was reproduced in a test or traced in the code first.

- **Free Up Space could delete an edit the server did not have.** It now skips a photo with an
  edit queued or being sent, or modified since the bytes the server holds were read, and checks
  again after the confirmation.
- **Free Up Space could delete files that were never uploaded.** Backup sends one still or video
  (and a Live Photo's video), so the RAW half of a RAW+JPEG pair, the original behind an edit,
  a slow-motion video's settings and the rest of a burst exist only in the photo library. Those photos are no longer offered.
  Uploading the extra files is not built.
- **Free Up Space trusted the cache, and said it affected one device.** A copy deleted on the
  server since the last sync still counted as a backup, so the server is now asked about every
  photo (`bulk-upload-check`, and each Live Photo's video) before anything is deleted; if it
  cannot answer, nothing is. A PhotoKit delete also reaches iCloud Photos and the user's other
  devices, which iOS gives no way to avoid, so Settings now says so.
- **Any 2xx answer to an upload counted as a backup.** A captive portal's sign-in page did too.
  An upload now succeeds only when the response names the stored asset; anything else pauses
  uploads and is retried, and the duplicate check settles an upload that did land.
- **`http://10.example.com` counted as a local address**, which hid the unencrypted-connection
  warning. Private ranges are now matched against whole IPv4 addresses only.
- **The old account's cookie outranked a new API key.** Immich sets a session cookie at sign-in
  and checks it before the header credential, and `URLSession.shared` kept it across Sign Out. All
  requests now go through `ImmichTransport`, which has no cookie store, and cookies saved by
  earlier versions are deleted at launch.
- **Sign Out left the session alive on the server.** Sign Out and Remove Server Data now call
  `POST /auth/logout` for a session token, without waiting for it. API keys are left alone.
- **Sign Out left backup on**, against §13, so signing in to another account started sending it
  this device's library. Sign Out and Remove Server Data now turn backup off, and the next sign-in
  asks what to back up. The library scan re-applies that choice to photos already in the queue.
- **An upload that finished after switching accounts counted as a backup on the new one**, which
  never received the photo. Uploads now carry the sign-in they were queued under, and an outcome
  from an earlier one only returns the photo to the queue.
- **A late 401 from an old upload could end a new sign-in.** A refused upload now makes the engine check the current credential against
  `/users/me`, and only that being refused expires the session.
- **API keys followed redirects to other hosts.** `URLSession` strips only `Authorization`.
  `RedirectGuard` strips both, unless the host and port are the same or HTTP became HTTPS. Background
  uploads and video playback are not covered: iOS follows their redirects without asking the app.
- **The stored token could move to another device in a backup.** Its Keychain item is now
  this-device-only, including one stored by an earlier version. A restored phone signs in again.
- **Editing a photo again during its first push left two copies on the server.** Both pushes
  replaced the same old asset. Pushes of one photo now take turns (`KeyedLock`).
- **Two quick rotations of a server-only photo lost one.** Both started from the same original.
  They now take turns, and `replaced_assets` records which asset stands in for which, so the
  second starts from the first one's result.
- **A queued rotation could bring an old version back.** Left in the queue while a later rotation
  succeeded, it was then applied to the replaced asset. An edit now first takes in whatever is
  queued for the photo, including a replacement that was uploaded but never finished.
- **A second rotation in the viewer failed with "no longer available".** Rotating a server-only
  photo gives it a new id, but the viewer kept the old one. Old ids now resolve to the current
  asset, and the viewer adopts the new one.
- **One photo the server no longer had made a whole delete fail**, after the local copies were
  gone: Immich refuses a batch that names an unknown asset. The batch is now split until only
  the unknown ones are left out.
- **Deleting a backed-up photo offline deleted only the phone's copy.** Its server copy took its
  place in the grid as a blank tile, and stayed. Deletes are now stored in `deleted_assets`,
  hidden at once, and sent when the server can be reached. §13 used to rule out an offline
  queue for this.
- **A sync already under way when a photo was deleted showed it again**, because its answer was
  from before the delete. Such an asset now stays hidden until a sync that began later says
  otherwise, which is also how one restored on the server comes back.
- **Deleting a photo just after its upload finished left the server's copy.** The delete relied
  on the timeline, which hears of an upload a couple of seconds late, and looked before the
  system's confirmation. It now reads the links themselves, again after the confirmation.
- **A photo deleted while uploading came back.** The upload carried on and was then linked as a
  backup. Deleting now cancels it, and if it lands anyway `deleted_uploads` has the server's new
  copy deleted. A photo recovered from Recently Deleted is backed up again.
- **A queued edit brought a deleted photo back.** Deleting a photo now drops its queued edits,
  and deletes a replacement one of them had already uploaded.
- **Deleting a photo while its edit was being sent brought the edited copy back.** The edit now
  notices, once its upload is done, that the photo is gone, and deletes the new copy as well.
- **An upload or edit that finished during a full sync lost its link to the photo**, which then
  showed twice. The end of a full sync drops what the server did not mention; it now keeps what
  this device sent after the sync began.
- **Deleting or editing one of two identical photos removed the other's backup.** They share one
  server copy, linked to only one of them. Deleting now hands the copy over to the photo that
  stays, and editing leaves it in place beside the edited one.
- **Rotating an animated GIF kept only its first frame**, and on the server that replaced the
  original. Every frame of a GIF or animated PNG is now rotated. Where the result could not be
  animated, such as a WebP or a JPEG that Photos asks for, the rotation is refused.
- **An edited photo left its albums, shared links and favorites.** Its replacement is a new asset.
  `PUT /api/assets/copy` now carries them over before the old asset is trashed. An API key needs
  the `asset.copy` permission for this; without it the edit still goes through.
- **Signing out lost edits still waiting to be sent.** On signing back in, the photo matched the
  server's old copy and counted as backed up. A wipe now keeps `modified_at`, set to a date long past
  for a photo with a queued edit, so the next library scan queues the edit again.
- **A sync line that could not be read was skipped for good if more followed in a later chunk.**
  Its checkpoint was held back only within its own chunk, and the next chunk's ack covered it. It
  is now held back for the rest of the sync, so the server sends the line again.
- **One edit the server kept failing on blocked every edit queued after it.** The retry stopped at
  the first 5xx. That edit now waits its turn and the rest go ahead; three server errors in a
  row still stop it.
- **A photo missing from the library for a moment was never backed up.** Narrowed photo access or
  iCloud Photos still loading marked it as impossible to back up. It now leaves the queue, and the
  next library scan that sees it queues it again.

### Live Photos (2026-12-22)

§23 describes the design. The server's behaviour was read from Immich's v3.1.0 and v4.0.1 source.

- **Free Up Space could delete the only copy of a Live Photo's video**, because a still's checksum
  was taken as proof that the whole photo was backed up.
- **Checked in the simulator against `Tools/mock_immich.py`:** backup of new Live Photos; repair of
  stills already on the server; killing the app with videos in flight; rotating a local and a
  server-only Live Photo, including the server choosing the outdated video; playback of both;
  pressing on text and off it; and Save Image from the share sheet, which saved a pair.
  `PhotoLibraryEditTests` checks that both halves exported after a real PhotoKit edit still pair.
- **Tried on a phone against a real server** by the app's owner, who reported it working. Which
  cases that covered was not recorded.
- **Not specifically checked:** iCloud-only originals, a partner's motion, Messages and AirDrop.
  The mock was extended for this change, so it cannot falsify what was assumed about the server.

### Crop, Adjust and Resize (2026-12-22)

§13.5 describes the design. What was learned building it:

- **Rotation no longer compounds re-encoding.** It adds a turn to the saved recipe and renders
  from the original. Photos edited by another app still start from their current rendition.
- **Checked in the simulator:** `PhotoLibraryEditTests` edits, reopens, re-edits and reverts a
  JPEG, a HEIC and a Live Photo in the real photo library. It is off by default; see the file for
  how to run it. The mock server covered replacing the server copy, the queued retry after
  failed uploads, server-only photos and partners' photos.
- **Not checked:** the time to save a 48 MP photo or a Live Photo on a phone, originals that are
  only in iCloud, and a real Immich server.

### Sync and edit fixes: replacements, retries, trash, later edits (2026-11-15)

Seven findings from a review of sync and editing, fixed in seven commits. What was observed
for each:

- **A replaced asset took its local photo's link back (finding 1).** After a rotation, the
  next sync reports the old asset as trashed, still carrying the checksum the local photo
  was linked under, and its checksum upsert pointed the link at the trashed copy. Reproduced
  by `ReplacedAssetLinkTests.testTrashedOriginalDoesNotTakeTheLinkBackFromItsReplacement`,
  which failed before the fix. A trashed asset now releases its link and claims none.
  Against the mock: rotate a backed-up photo, refresh twice, one tile, one link naming the
  newest id.
- **Rotation re-keys the link (D10 deviation).** An online rotation used to download the
  server file and rotate it separately, so the two copies never had the same bytes and no
  checksum could link them again. A photo with a local copy now pushes its local rendition;
  only remote-only assets still take the download path. The link and `backup_state` take
  the new checksum, so the link survives a full replay (`ReplacementTests`).
- **Capture time zone lost on replacement (finding 8).** Checked on the local v3.2.4 server:
  `PUT /api/assets/{id}` with `dateTimeOriginal` `2026-08-18T10:00:00.000+11:00` left
  `fileCreatedAt` `2026-08-17T23:00:00.000Z`, `localDateTime` `2026-08-18T10:00:00.000Z` and
  EXIF zone `UTC+11` unchanged. The form the old code sent, the local time written as "Z",
  moved `fileCreatedAt` to `2026-08-18T10:00:00.000Z` and the zone to `UTC+0`. The offset is
  now recovered from `localDateTime - fileCreatedAt` and sent with the instant.
- **A half-finished replacement left two live assets (finding 7).** The pending edit now
  remembers the uploaded replacement. Against the mock, with `DELETE /api/assets` failing
  once: one upload, the failed delete, then on foreground the retry finished it with no
  second upload; one live asset, `pending_edits` empty.
- **Failures stranded photos (findings 2, 3).** One failed checksum marked a photo
  `ineligible` for good, and five failures of any kind abandoned it. Now everything backs
  off and is retried (§12). Against the mock, 502 to five uploads: neither photo ended
  `failed`, retries came about 60 s and then about 240 s apart, and uploads resumed without
  a relaunch. The plan asked for 20 failures; 5 were run because the pause reaches its
  15-minute cap after 6.
- **A copy in the server's trash counted as a backup (finding 5).** Checked on v3.2.4:
  `DELETE /api/assets` without `force` trashes; the next `sync/stream`, incremental or
  reset, re-sends the asset with `deletedAt`; `bulk-upload-check` answers `reject`,
  `duplicate`, the asset id and `isTrashed: true`; uploading the same bytes again answers
  200 `{"status":"duplicate","id":<trashed id>}`; `POST /api/trash/restore/assets`
  `{"ids":[id]}` answers 200 `{"count":1}`, after which `isTrashed` is false and the next
  incremental stream re-sends the asset with `deletedAt: null`. Against the mock: trash an
  uploaded asset, sign out, sign in; the dedupe restored it and nothing was uploaded.
- **Edits made after an upload were never pushed (finding 6).** `backup_state.modified_at`
  records `PHAsset.modificationDate` when the bytes the server holds were read; each
  enumeration compares it (§12, D22). The scan is covered by `BackupQueueTests` only; no run
  edited a photo outside the app. Against the mock, the older path for an edit made while
  its upload is in flight still worked with the new replacement: the photo was pushed once
  the upload finished, and the old asset was trashed.

Known limits, not fixed:
- Edits made before this version was installed are not found: the first scan can only take
  a baseline.
- PhotoKit moves `modificationDate` for changes that leave the bytes alone, such as
  favouriting. Each costs one hash of the asset and pushes nothing.
- The first upload of a photo already edited when it is uploaded is named "FullSizeRender"
  (seen against the mock), as before.

`Tools/mock_immich.py` now behaves as v3.2.4 did above: it trashes rather than forgets,
re-sends changes through `sync/stream` by sequence number, restores, stores
`dateTimeOriginal`, serves originals, and has `/mock/fail` and `/mock/upload-delay` control
routes. It does not read EXIF, so its uploads report `localDateTime` equal to the multipart
`fileCreatedAt`; the offset path is covered by the real-server check above and by
`ReplacementTests`.

Cost of the scan (plan 8.6), measured on an iPhone 13 with a 1,445-asset library: a warm-up
pass, then each variant in both orders, over four launches (8 samples each). Enumerating
identifier and creation date as before: best 33.6 ms, median 34.0. Adding
`modificationDate` and the media kind read through a whole `AssetStub`: best 36.4, median
37.0. Adding `modificationDate` and only the kind: best 34.0, median 35.1. Building the stub
also faults in location, size and duration, which cost more than the date did, so the scan
reads only the kind (`MediaKind(_:)`). Scaled linearly to 70,000 assets that is roughly 50 ms
more per scan; no library that large was measured.

Not verified on a phone, in the plan's words "unverified": cropping a photo in Photos after
upload, rotating a HEIC and checking its time zone in Immich's web UI, favouriting in Photos
causing no upload, and rotating a Live Photo and a video.

### Sync applied as it downloads (2026-10-05)

On a real v3.0.3 server, signing in to an account whose partner shares 113,040 assets showed
**no partners button for minutes**: no button, no progress, no error. `syncStream` read the
whole `sync/stream` body into memory and wrote it in one transaction, and the partner change
notification fired only after that. The download took minutes, and all that time the database
held nothing at all. The settings progress row counted only the user's own assets, so for an
account with none it read "0 items catalogued" throughout. Against the 815-asset test partner
the same wait was under a second, so every earlier run looked correct. That a sync was still
running, not failing, showed up only by reading the database (no `last_synced_at`, no
`auth_user_id`) and then watching the log line arrive.

* **`ImmichClient.syncStream` yields lines as they arrive.** A per-task
  `URLSessionDataDelegate` cuts the body into lines (`NDJSONLineSplitter`). It does not use
  `URLSession.bytes`, which yields one byte per iteration, far too slow for a body past a
  hundred megabytes. Holding the whole body in memory goes away too.
* **`RemoteLibraryService` commits, announces and then acks a chunk about every 2 s**, with
  a 20,000-line cap per chunk to bound memory. Commits are cut by time because each one costs the
  timeline a rebuild. Acking only after the write means an interrupted sync resumes from the
  last stored chunk.
* **A replay no longer clears the cache up front.** In one transaction that was invisible, but
  committed in chunks it would empty the grid for the whole download. Instead the replay
  remembers the ids it mentions, and its final transaction drops every server row,
  partner row and server half of a link that it did not mention. That leaves exactly what
  clear-then-apply did. Backup state is still not touched.
* **An interrupted replay is finished by another replay.** Its early chunks are stored and
  acked, but the sweep never ran, so `kv.unfinished_replay` is set with the first chunk and
  cleared by the sweep. While it is set, the next sync asks for `reset: true` even if the caller
  asked for an incremental one. Otherwise rows deleted on the server before the replay would
  never be mentioned again and would stay forever.
* **The sign-in progress row counts partner assets separately** (`SyncProgress`).

Testing caveat: a `URLProtocol` stub that fails straight after loading data has the data
discarded by URLSession. The delegate never sees it, which is not what a real dropped
connection does. The interrupted-replay test therefore interrupts by failing the first chunk's
ack instead.

### Partner sharing (2026-10-04)

Built as described in §22, which is placed before this log so that the log stays last.
`Tools/mock_immich.py` now models the partner part of `sync/stream`: `--partners N` sets how
many partners share with the user, plus one share in the other direction that the app must
ignore. Acks are kept per checkpoint, and sync refuses API keys as the real server does.
### Remote video playback (2026-10-04)

Before this change, a video that existed only on the server could not play. §10.1 planned
the playback path and `ImmichClient` already had `playbackURL(id:)` and `playbackHeaders()`,
but `VideoPlaybackProvider` never used them. It threw for every remote-only video, and the
viewer said "This video isn't available."

It now builds an `AVURLAsset` on `/api/assets/{id}/video/playback` and passes the credential
in the `AVURLAssetHTTPHeaderFieldsKey` option. That one mechanism covers both session tokens
and API keys, and AVFoundation sends the headers on every range request it makes. The key is
not among AVFoundation's published constants. Two public alternatives were rejected:
- **Query parameters.** Immich accepts `sessionKey`/`apiKey` this way, but it writes the
  secret into server and proxy access logs.
- **`AVURLAssetHTTPCookiesKey`.** It works for the `immich_access_token` cookie, but API keys
  have no cookie form.

A resource-loader delegate would avoid private keys entirely, but it would proxy every byte
through the app.

The asset's `isPlayable` is loaded before the item is handed to the player. Without that, an
unreachable server or a rejected credential left the page on a spinner forever; now it shows
the page's error message.

Verified in the simulator against `Tools/mock_immich.py`. The mock now sends its synthetic
assets through `sync/stream` and serves a real H.264 clip with HTTP range support. The 37 s
clip played with every range request authenticated; the same request without the header gets a
401. With the mock stopped, the page showed the error message. **Not yet run against a real
server.**

Sharing a remote-only video is still unsupported. It needs the whole file, and
`ImmichClient.originalData` holds an original in memory, so it needs a download to disk first.


### Sign-out drops server assets (2026-09-27)

Sign Out used to keep the remote cache for offline browsing (§13). In practice a signed-out
grid showed server photos whose thumbnails were cached but whose full images could not be
fetched, so they opened black; after signing in to another server they stayed indefinitely,
because a `reset` sync only upserts. Sign Out now wipes the remote tables and the thumbnail
cache. Assets with a local copy keep showing from PhotoKit.

The wipe keeps the local half of each `facet_links` row: a local checksum is computed only
while its `backup_state` row has none, so dropping it would leave the photo unlinked from its
copy on the next server and shown twice. `uploaded` backup rows go back to `pending`, so the
next server is asked whether it has them rather than assumed to.

An expired session keeps its cache, so sign-in also records its account in `kv`
(`cache_owner`) and wipes first when a different one signs in. A sync still downloading when
the user signs out discards its result rather than restoring the wiped rows.

### Live Text in the viewer (2026-09-27)

D25. Written without a build, on Linux. Built and driven on the iPhone 17 Pro simulator
(iOS 26.5) afterwards, using a generated menu photo that contains a URL and a phone number:

- It compiles cleanly against the VisionKit API as written.
- The simulator supports `ImageAnalyzer`. Analysis finds the text, and the toolbar button
  appears. On a photo without text the button stays hidden and nothing else in the toolbar moves.
- Highlight mode lines the boxes up with the text, underlines the data detectors, and fills the
  button. The boxes still line up after pinching well past 1×, i.e. after the full-resolution swap.
- Long-press selects, with Copy / Select All / Look Up. Copy put the selected word on the
  pasteboard (read back with `simctl pbpaste`).
- While text is selected, a horizontal swipe does not page, and a tap clears the selection
  without toggling the chrome. While text is highlighted, swipe-down does not dismiss. With
  highlight off (the control), a tap toggles the chrome and swipe-down dismisses as before.
- Paging away and back clears highlight and selection.

`preferredInteractionTypes = .automatic` includes subject lifting. The simulator logs
`RemoveBackground … unsupported device` (Code=-8) for it. That is harmless there, but on a
device long-pressing a subject will probably offer to lift it.

Still unverified: tapping a data detector, whether Look Up / Translate present, double-tap zoom
and dragging selection handles, a rotate reloading the page while Live Text is active, and
anything on hardware (real HEIC photos).


### A "queued retry" that DESIGN.md described but nothing implemented (2026-09-23)

Testing the sync/stream fix below (same session) went on to test D10's partial-rotation path
directly: stopped the Immich server, rotated a local+remote asset in the viewer, and confirmed
via device log that the local PhotoKit edit succeeded while the remote leg failed —
`rotate failed for L:...: serverCopyNotRotated(underlying: ImmichError.unreachable)`, exactly
the code path D10 describes. But nothing retried it. `PhotoActionService.rotateOne` threw the
error for the toast and did nothing else; there was no queue, no persisted state, nothing that
would run again later. D10's own words — "remote failure → partial-success toast + queued
retry" — described a mechanism that had never actually been built, the same gap already found
in D9's pull-to-refresh claim two entries up. (A side investigation into whether the local edit
itself had actually persisted turned out to be a red herring — a testing-methodology mistake,
not a bug: no true pre-rotation baseline had been captured, so "unchanged" was really two
already-rotated readings compared against each other. Direct disk inspection — `3000×2002`
original vs `2002×3000` current adjustment output, a genuine baked-in swap, `sips`/`PIL` on the
raw files, bypassing the app entirely — confirmed the local rotation was correct all along.)

D22 (§3) is the fix: `pending_edits`, generalised over `edit_type` so a future edit kind is a
new case rather than a schema change. Its reconciliation strategy follows directly from the
false start above: the first design queued a rotation *delta* (net quarter-turns) to replay
later, and lost that design in review specifically because a delta assumes a baseline that a
concurrent remote-side change (or just time) can invalidate silently. The shipped design instead
reads local truth fresh at retry time whenever a local facet exists — nothing is remembered,
so nothing can drift. Only a remote-only asset (no local facet to read) falls back to storing
the operation, which carries the same last-writer-wins exposure the *online* path already has,
not a new one.

Driven from `StartupSequencer` (after a successful `syncStream` — proof the network round-trip
works right now) and from `SyncEngine`'s existing background task, rather than registering a
second `BGTaskScheduler` identifier for what is normally a very small queue.

### Hard deletes could sit unsynced for a week (2026-09-23)

Found by driving remote sync against a real server rather than trusting the design: signed in,
let the app sync, deleted an asset server-side (`DELETE /api/assets`, `force: true`), then tapped
"Refresh Now" twice. The "Last refreshed" timestamp updated each time — the sync genuinely ran —
but the deleted photo never left the grid. Direct inspection of `remote_assets` confirmed it: the
row stayed at `is_trashed = 0`, and the table held one more row than the server's own asset count,
unchanged across both refreshes.

Root cause: `deltaSync()` replayed `search/metadata`, which simply stops listing a hard-deleted
asset rather than reporting its removal — there is nothing in that response to notice. The actual
fix, `reconcileDeletions()` (a full-ID sweep), was only ever invoked from `StartupSequencer`
behind a 7-day cursor (D9's "weekly" sweep). D9 also said the sweep should run "on pull-to-refresh"
— but no `UIRefreshControl` existed anywhere in `GridViewController`, so that half of the design
was never built. Net effect: a server-side hard delete would not disappear from the app until a
week had passed, and nothing the user could tap made it happen sooner.

The fix replaces the mechanism rather than patching the trigger. Immich v3.1.0 exposes
`POST /api/sync/stream` (stable since API v2) — verified live: hard-deleting an asset and calling
`sync/stream` again on the same cursor returned an explicit `AssetDeleteV1` line for it, the very
next call, no sweep involved. `RemoteLibraryService.syncStream(reset:)` now replaces `fullSync`,
`deltaSync` and `reconcileDeletions` outright: `reset: true` on first sign-in, `reset: false`
everywhere else (foreground, Settings "Refresh Now", and a newly-added pull-to-refresh on the
grid — cheap enough to offer directly now that a sync is a bounded delta, not a full page-through).

Two easy-to-conflate namings, both pinned in `ImmichTests`: the sync *request* type is plural
("AssetsV2"/"AssetExifsV1"); each returned *line*'s `type` is singular ("AssetV2"/"AssetExifV1").
EXIF arrives as its own line (`AssetExifV1`), independent of and interleaved with the asset line
it describes — `RemoteAssetRecord.apply(_:)` overlays each onto whatever is already cached rather
than reconstructing the row, or an asset-only line on a later sync would silently erase EXIF/GPS
the previous sync had already stored.

Re-verified end to end against the real server after the change: two separate hard deletes, one
picked up by pull-to-refresh and one by "Refresh Now", both removed from `remote_assets` on the
very next call, local row count landing exactly on the server's own asset count each time.

### Zoom stopped short of a photo's own pixels (2026-09-16)

Reported as "zooming into a high-resolution photo shows it at lower than native
resolution". The `fullResolution` upgrade was firing and arriving correctly — the
ceiling on how far you were allowed to zoom was the defect.

`maximumZoomScale = fitScale * 4` is measured against the **screen**: it caps the
photo at four viewports wide however many pixels it holds, so the higher the
resolution the smaller the fraction of it that can ever be reached. Measured on an
iPhone 17 Pro (402 pt wide) against a striped test chart, reading the framebuffer
rather than judging sharpness by eye:

| original | at maximum zoom | source stripe period | on-screen period |
|---|---|---|---|
| 12 MP (4032 px) | 1.20× its pixels | 4 px | 4.78 device px |
| 48 MP (8064 px) | **0.60× its pixels** | 4 px | **2.40 device px** |

So a 48 MP photo could only ever show 36 % of its pixels, and pinching further just
rubber-banded. Exactly the photos with the most detail were the ones whose detail was
unreachable — which is why the report was specific to high-resolution photos. The
ceiling is now `max(fitScale * 4, image.scale / screenScale)`: the second term is the
scale at which one image pixel covers one device pixel, past which there is nothing
more to reveal. The chart now measures a 4.00 px on-screen period at maximum zoom —
1:1, no resampling. Nothing changes for photos of 4 viewports or fewer (a 12 MP
original still tops out at 4× fit), so this is a widening of §13.2's "max 4×", not a
replacement.

Three further defects on the same path, all found by instrumenting the run:

1. **The swap did not preserve the zoom.** `zoomScale` is relative to the image's own
   pixel size, so it means something different for every rendition; carrying the raw
   number across meant a photo the user had magnified 1.2× jumped to the maximum the
   instant the full-resolution image landed — 600 ms after they had let go. A
   `ZoomAnchor` (magnification relative to aspect-fit, plus the centre point in unit
   image coordinates) now carries the *view of the photo* instead of the number.
2. **A rendition arriving mid-pinch fought the gesture.** UIScrollView derives
   `zoomScale` from the scale at the gesture's start, expressed in the outgoing image's
   coordinate space, so re-laying out underneath it snaps. Held until the fingers lift.
3. **The full-resolution request belonged to the pager, keyed to `currentCell()`, on a
   single shared token.** Any other page's request cancelled it, and a delivery that
   landed after the user had paged on was discarded for belonging to a different asset.
   Since the trigger is one-shot, a page that lost its request that way stayed on the
   screen-sized preview however far it was zoomed. It is now the cell's own request,
   with its own token, cancelled in `prepareForReuse`. Relatedly, `configureZoomScales`
   steps `zoomScale` through 1× with the limits relaxed, and `scrollViewDidZoom` read
   that as a user zoom — it would have spent the one-shot trigger on a request nobody
   asked for and left none for the real pinch. Guarded.

`fullResolution` requests now use `.highQualityFormat` + `resizeMode = .none`. `.fast`
is free to return a rendition merely "similar to" the target, which is the wrong
contract for a variant whose entire point is the asset's own pixels, and a degraded
first delivery cannot improve on the preview already on screen. Opening a photo is
untouched: it still requests `viewerPreview` alone, and fix (3) removes a spurious
full-resolution fetch that could fire at open time.


### M10 — complete (2026-08-29)

Shipped as designed; the measurements are below and two design claims were wrong.

**The model contract had to be measured, not read.** §19.4 originally said CLIP
takes 224 px inputs. MobileCLIP-S0 takes **256×256**. `Tools/modelprobe.swift`
compiles a package and prints its real input/output description; that is now the
authority, and the doc was corrected. Also learned both encoders are fixed
batch-1, so `MLBatchProvider` amortises call overhead rather than filling a wider
tensor.

**The tokenizer is pinned to an external reference.** Expected token ids in
`CLIPTokenizerTests` come from HuggingFace `transformers`, never from this code.
This is the AGENTS.md "a mock you wrote yourself cannot falsify your own
assumptions" trap in its purest form: a self-consistent tokenizer encodes a
*different sentence* than the user typed and still returns a plausible 512-dim
vector, so search degrades with nothing failing. `"mobileclip"` tokenizes to
`[9451, 944, 8546]` — `mobi|lec|lip`, not the `mobile|clip` that reading the
vocabulary suggests, and the app's own name run together gives `biscu|ittin`,
which crosses the seam between its two halves. A second pin covers the `</w>`
end-of-word marker, which the vocabulary carries as separate entries: `"tinfoil"`
opens with the bare `tin` (1310) where a standalone `"tin"` is `tin</w>` (5420).

`tin` carries that case rather than `biscuit` because the vocabulary has **no
bare `biscuit`** — it exists only as `biscuit</w>` — so no compound can reach the
marker through it. Renaming the app therefore could not be a string substitution
here: the ids were re-derived from the reference on Python 3.12 (the system 3.14
cannot run it), and the reference was re-validated first against the bundled
vocabulary and against every sequence already pinned.

**One control experiment covered what no unit test could.**
`Tools/clipprobe.swift` ran a fixed prompt set against four photos of known
content. Each ranked its own caption first at roughly twice the runner-up
(flower 0.273, leaf 0.254, waterfall 0.252 / 0.273). Tokenizer, preprocessing and
comparison are only correct *together*, and this is what showed they are —
including that the exported model bakes in its own normalisation, which nothing
in the file format states.

**Measured on an iPhone 13, 2,721-asset library:**

| | result |
|---|---|
| Full first index | 2,721 assets in under 90 s (budget was ≥ 5/s) |
| Query, worst observed | 55 ms — `person`, first after a pause |
| Query, typical | 6.5–27 ms |
| Scan alone (2,721 vectors) | 3.2–24 ms |
| P8 budget | 150 ms at 10k assets |

Scan cost is roughly linear in library size, so 10k assets extrapolates to well
inside the budget; that projection is *not* measured and 100k libraries remain
untested (§19.7 keeps ANN as the escape hatch if it ever stops holding).

**Watching the wrong log channel cost a diagnosis.** The first device run looked
like indexing had never started — no output for 90 seconds. It had in fact
finished the entire library. `Log.search.info` goes only to os_log, which
`devicectl --console` does not relay (AGENTS.md already records this about
`Log.device`; the lesson generalises to any new category). The store count, once
logged through `Log.device`, showed 2,721 rows.

**The grid now separates the live timeline from what is displayed.**
`GridViewController.displayed` returns search results when a search is active and
the timeline otherwise; every index-path resolution goes through it. Snapshots
keep arriving underneath results without replacing them, and cancelling search
re-applies whatever the timeline has become. Resolving an index path against the
timeline while results were on screen would open the wrong photo.

**Deferred, and why.** The `requiresExternalPower` `BGProcessingTask` for
first-index backlogs (§19.4) is not implemented: the full index finished in one
foreground session on a 2,721-asset library, so the backlog path has no evidence
behind it yet. It matters for libraries an order of magnitude larger — where it
should be written against a real measurement rather than a guess.

### M1 — complete (2026-08-18)

Delivered: Xcode project (hand-written `project.pbxproj` using Xcode 16+
filesystem-synchronized groups, so new source files need no project edits), GRDB
7.11.1 via SPM, zero-I/O `AppEnvironment` + `StartupSequencer`, `LocalLibraryService`,
`TimelineIndex`/`TimelineStore` with boot cache and incremental apply, `ImageLoader`,
`AppDatabase` (schema migrated, opens lazily), and the grid with day/week/month
grouping, pinch columns, and video duration badges. 37 unit tests, all passing.

Verified on an iPhone 17 simulator against a 74-item library (65 generated photos with
EXIF dates and GPS, 3 videos, 6 stock images): 3-column default grid, correct
newest-first ordering, `Today`/`Yesterday`/week-range/month headers, pinch stepping to
5 columns, duration badges (`0:04`, `0:23`, `1:15`), boot-cache repaint on relaunch
with grouping and column count persisted, and — the D20 path — 68 assets added by
`simctl addmedia` appearing in the running app without a rebuild.

### Deviations from the design (all deliberate; the design text above is updated to match)

| Area | Design said | Built instead | Why |
|---|---|---|---|
| `LocalLibraryService` | `@MainActor final class` | plain `final class`, `@unchecked Sendable` | Every method touches the photo database; §14 P3 forbids that on the main thread. PhotoKit is thread-safe. |
| `ImageLoader` | `actor`, `AsyncStream<UIImage>` per request | thread-safe `final class`, `requestImage(…) -> ImageRequestToken` + `cancel` | Cells issue and cancel a request on every reuse during a flick; an actor hop and a per-cell `AsyncStream` allocation cost responsiveness (P4) for no safety gain. The P3 guarantee (no main-thread decode) is unchanged. |
| `GridScreen` | SwiftUI nav/toolbar wrapping the grid | SwiftUI wrapper hosting a UIKit `UINavigationController` | The grid owns its nav bar, grouping menu and (M2) the custom zoom transition; a SwiftUI-owned toolbar does not survive that. |
| `TimelineStore` | index logic inline in the actor | ordering logic extracted to a pure `TimelineIndex` value type | Makes the D20 invariant directly testable — `testIncrementalMutationsMatchFullRebuild` asserts an incremental sequence equals a full rebuild. |
| — | (not specified) | new `PHAssetResolver` | Stubs hold no `PHAsset`, and resolving one identifier per cell is a photo-DB query per tile. Batches lookups behind a bounded LRU. |

### M2 — complete (2026-08-18)

Delivered: the full-screen viewer (requirements 5–9). Horizontally-paging `UICollectionView`
(not `UIPageViewController`) with `ViewerPageCell` hosting either a `ZoomablePhotoView` or a
`VideoPlayerPageView`; `ViewerZoomAnimator` flying from the tapped tile using the already-decoded
grid thumbnail; direct-manipulation swipe-down dismissal; the gradient `ViewerToolbar`; and the
SwiftUI `InfoSheet` backed by `MetadataService`.

Verified on the simulator: tap opens the viewer, horizontal swipe pages between assets with
correct aspect-fit for both landscape and portrait, single tap toggles toolbar *and* status bar,
swipe-down returns to the grid, videos autoplay with a working scrubber and elapsed/remaining
times, rotate controls are correctly disabled on video pages (D10), and the info sheet renders
filename, capture date, dimensions with megapixels, file size, camera/lens/exposure/focal length,
a map with reverse-geocoded place name, and the availability badge.

Two real bugs found and fixed during verification:

* `ZoomablePhotoView` computed its zoom scales only on bounds changes, so an image arriving
  after the last layout pass left the image view at zero size and the page rendered black.
  `setImage` now reconfigures explicitly, and the scale limits are relaxed before resetting to
  1× because `UIScrollView` clamps `zoomScale` to the *existing* range — a stale range from the
  previous image would otherwise distort the new one.
* The video scrubber overlapped the toolbar buttons: the toolbar's controls were pinned to the
  top of its gradient area rather than its bottom safe area, and the video inset was computed in
  `cellForItemAt` when `safeAreaInsets` were still zero. Controls are now bottom-pinned and the
  inset is applied at layout time.

Rotate and delete remain wired to no-ops pending M3's `PhotoActionService`; the controls are
present and correctly enabled/disabled by media kind so the layout is final.

### M3 — complete (2026-08-18)

Delivered: the rotation architecture and local actions (requirement 10). `AssetRotator` +
`RotatorRegistry` dispatch by `MediaKind` with only `ImageRotator` registered in v1;
`LocalAssetEditor` commits through PhotoKit's content-editing flow so originals stay revertable
and successive rotations stack; `PhotoActionService` orchestrates batches with bounded
concurrency and per-asset outcomes; `Toast` reports partial failures and skips.

Rotation direction was wrong on first implementation — a clockwise tap rotated
counter-clockwise. `RotationTests` now pins the property that was broken: a marker in the
visual top-left must land top-right after a clockwise turn, bottom-left after a
counter-clockwise one, and four clockwise turns must restore the original geometry.

Verified on the simulator: rotate-right turns the image clockwise and persists to the photo
library (dimensions swap, grid tile and viewer re-fit), four turns return to the original,
delete shows the system confirmation with no redundant app dialog for local-only assets (D11),
and the viewer advances to the next asset afterwards.

A second coordinate-convention trap cost time here and is worth knowing: `CGContext.fill` draws
in user space (y-up from bottom-left) while indexing a bitmap's backing memory is y-down from
the top. A flip added to the test's pixel reader silently inverted every assertion and made a
correct rotator look broken. See the note in `RotationTests.readPixels`.

### M4 — complete (2026-08-18)

Delivered: grid multi-select (requirement 11). `SelectionController` owns membership only;
`SelectionToolbar` mirrors the viewer's action set on a material background, since it sits over
the light grid rather than a photo.

Long press enters the mode with the pressed tile selected and fires haptic feedback; tapping any
other tile toggles it; the nav bar swaps the grouping menu for a live count and Cancel; the grid
gains a bottom inset so the last row stays reachable. Rotate and delete route to the same
`PhotoActionService` the viewer uses, so batch behaviour, skip reporting and confirmations are
identical by construction. Selections are pruned against each incoming snapshot, so assets
deleted here or on another device cannot linger in a live selection.

Verified on the simulator: long press selected one tile, taps grew it to three with check
overlays and a live count, batch rotate applied to all three and exited the mode cleanly.

### M5 — complete (2026-08-18)

Delivered: the Immich read path (requirements 12–13). `ImmichClient` (storage-free, typed,
timeout-bounded), `ImmichAuthSession` (Keychain token, version gate, URL normalisation),
`RemoteLibraryService` (paged full sync, `updatedAfter` delta sync, deletion reconciliation),
`RemoteThumbnailCache` + `DiskCache`, `RemoteImageFetcher`, and the SwiftUI settings form.
`TimelineStore` now merges remote stubs with local ones, collapsing checksum-linked pairs into
a single two-facet asset, and `PhotoActionService.delete` removes both copies (D11).

Verified end-to-end against `Tools/mock_immich.py`, a stand-in server that speaks the subset of
the API this milestone uses: sign-in, version gate, metadata paging, and thumbnails. The grid
showed remote assets interleaved with local ones by date, each carrying the cloud badge, with a
remote video's duration badge; relaunch restored the session from the Keychain and ran a delta
sync carrying the stored cursor.

Two real bugs surfaced only because the mock server was driven for real:

* The version gate parsed `"v3.1.0"` with `Int("v3")`, which is nil, so **every** real server
  would have been rejected as too old. Now parses the leading integer wherever it starts.
* `DiskCache` keyed files by `hashValue`, which Swift seeds randomly per process — the disk
  cache never survived a relaunch and every thumbnail was re-downloaded. Replaced with a
  deterministic FNV-1a hash; verified by relaunching and observing zero thumbnail requests.

Live verification against a real Immich v3.1.0 server is still outstanding; the endpoint shapes
in §7.1 remain the contract to validate against its `/api/docs` (D8).

### M6 — complete (2026-08-18)

Delivered: upload sync (requirement 14). `LocalAssetExporter` streams originals while hashing
them (SHA-1, chunked, so multi-gigabyte videos never sit in memory), `SyncEngine` runs the
enumerate/checksum/dedupe/upload pipeline with scope filtering and retry/backoff,
`BackupStatusStore` publishes the badge, and the settings screen gained the toggle, the scope
choice and the one-way upgrade.

Verified against the mock server: 73 assets enumerated and checksummed, `bulk-upload-check`
called, then real multipart uploads carrying the right `x-immich-checksum`. The queue drained in
rounds (65 → 57 → 49 → 41 → 33 outstanding). Then, with the local database deleted to simulate a
fresh install against an already-populated server, the run reported **73 duplicates and uploaded
nothing** — the D12 claim, demonstrated rather than assumed.

One crash-level bug surfaced, which unit tests could not have caught: `BGTaskScheduler.submit`
for an identifier that was never registered raises an **Objective-C** exception, which Swift's
`try`/`catch` cannot intercept, so the app aborted on every launch. Registration must happen
before launch completes, which is earlier than `AppEnvironment` exists — hence
`BackgroundTaskRegistrar`, registered from a `UIApplicationDelegate` and guarding every submit
behind `canSubmit`.

Deviation: the sync toggle and scope live in `UserDefaults` rather than the `kv` table of §7.3,
so they are readable without opening SQLite on the launch path (D19).

Not verified interactively: the settings **Toggle** did not respond to synthetic taps, although a
`Button` at a comparable position did. The underlying path was verified by enabling sync through
defaults and observing the full pipeline run. The toggle's wiring (`setSyncEnabled` → scope
prompt → `chooseScope`) still needs a human tap, or a UI test, to confirm.

### M7, M8, M9 — complete (2026-08-19)

**M7 — remote rotate and hardening.** `RemoteLibraryService.rotateRemote` downloads the
original, rotates it with the same strategy used locally, and replaces the asset, so server-side
thumbnails do not keep showing the old orientation. The local edit runs first because it is what
the user sees immediately; if the server copy then fails, `PartialRotationError` reports exactly
that rather than rolling back a correct local edit. The weekly hard-delete reconciliation sweep
(D9) is now driven from `StartupSequencer` via `needsDeletionSweep()`.

**M8 — Free Up Space.** `freeUpSpacePlan()` gates candidates on all three of: a checksum link
carrying both facets, `backup_state = uploaded`, and a matching non-trashed remote row. Anything
weaker and the local copy might be the only one. Execution deletes local copies in one batched
PhotoKit call; the assets stay in the timeline as remote-only. Reachable only from Settings,
never from the delete button (D11/D18).

**M9 — video and Live Photo rotation.** `VideoRotator` composes the quarter turn onto the track's
existing `preferredTransform` and exports with `AVAssetExportPresetPassthrough`, so streams are
copied rather than re-encoded — a large video rotates in roughly file-copy time with no
generational loss. `LivePhotoRotator` goes through `PHLivePhotoEditingContext` so the still and
its paired video stay in step; `LocalAssetEditor` routes it separately for that reason. Both are
registered in `RotatorRegistry`, which is the *only* change callers needed — the viewer and the
multi-select toolbar picked up video rotation from `canRotate(kind)` with no branching, which was
the point of designing rotation as a strategy in M3.

Verified: the viewer's rotate controls report `enabled: true` on a video page, where they were
deliberately dimmed through M3–M8.

### Live validation against a real Immich v3.1.0 server (2026-08-21)

The D8 caveat — that every endpoint shape had to be validated against a real server — was
finally discharged against a live v3.1.0 instance. Three assumptions were wrong.

**1. There is no endpoint that replaces an existing asset's file.** `PUT`/`POST` on
`/api/assets/{id}/original`, `/file` and `/replace`, plus `/edit`, `/rotate` and `/transform`,
all return the route-missing response. (Immich distinguishes *entity missing*,
`{"message":"Not Found"}`, from *route missing*, `{"message":"Cannot PUT /..."}`, which is how
this was established; a deliberately invented URL was used as the control.) `PUT /api/assets/{id}`
exists but is metadata-only.

D10's remote-rotation design was therefore unimplementable. **Revised (confirmed with the user):
rotate remotely by uploading the rotated file as a new asset, then trashing the old one**, with
the original's `fileCreatedAt`/`fileModifiedAt` carried onto the replacement. v3.1.0 honours
them and echoes them back in `localDateTime`, so the photo keeps its timeline position instead
of resurfacing as if taken now. The whole sequence — download, rotate, upload, trash, verify —
was executed against the live server: timestamp preserved, dimensions swapped 240×160 → 160×240,
old asset trashed and recoverable.

*Known cost:* the rotated copy has a new asset id, so server-side album membership, favourites
and ratings do not carry over. Accepted deliberately; there is no API that avoids it.

**2. Checksums are base64, not hex.** The asset DTO returns SHA-1 base64-encoded
(`41ipRRJcK31MhPDdCW6B8j/1JJo=`), while every locally-computed checksum here is hex and
`facet_links` is keyed on it. Storing the raw value meant a local and remote copy of the same
photo could never match, so it would render **twice** in the grid rather than once with two
facets — a direct break of D5. Now normalised to hex on ingest via `Immich.normalizedChecksumHex`.
`bulk-upload-check` happens to accept either encoding, which is why only the linking path broke
and why the mock — speaking this app's own hex convention — could never have caught it.

**3. `deviceAssetId`/`deviceId` are never returned**, even when supplied at upload. D5's
secondary linking path is dead; checksum is the only identity the server hands back, which is
what makes finding 2 critical rather than cosmetic. Dimensions also arrive top-level, not only
in `exifInfo`.

`Tools/mock_immich.py` now mirrors all three conventions, so it validates against reality rather
than against this app's assumptions.

### End-to-end run against the real server (2026-08-21)

The app itself — not curl — was pointed at a live Immich v3.1.0 and driven through sign-in,
metadata sync, upload of 73 assets, the merged timeline, and remote rotation. Four more bugs
surfaced that neither unit tests nor the mock could have caught.

**1. Sign-in could never succeed.** `/api/server/about` requires authentication on a stock
deployment, but the version gate called it *before* logging in, so sign-in failed before the
password was sent — and the resulting 401 was reported as "Session expired" on a screen where no
session existed. Login now happens first and the gate runs with the resulting token;
`invalidCredentials` is now distinct from `unauthorized`.

**2. `duration` is integer milliseconds, not a "H:MM:SS.sss" string** (4000 for a four-second
clip; null for images). Decoding threw, and because it threw mid-page it took the *whole* sync
down — 73 assets on the server, none in the app. Duration now accepts either form, and assets
decode individually so one unexpected field skips one asset rather than a page, which is what
§7 always claimed. Treating the number as seconds would also have labelled that clip "1:06:40".

**3. Rotation only resolved one facet.** `rotate()` used `asset(for:)` rather than
`fullyResolvedAsset(for:)`, so for a photo held both locally and on the server — which carries a
`.local` id — the Immich id was always nil and the remote branch never ran. The local copy
rotated and the server's copy silently kept its old orientation, precisely the divergence the
D10 discussion set out to avoid.

**4. `total` in a search response is the page count, not the library size.** Querying with
`size: 1` reports `total: 1` regardless of library size. Nothing depends on it (paging runs until
a page comes back empty), but it invalidated an early measurement during this run.

Confirmed working end to end: Bearer-token auth and the version gate; upload of 73 assets with
correct SHA-1 checksums; **73 of 73 linked on both facets with zero unlinked rows**, so the
checksum-normalisation fix genuinely collapses local and remote copies into single tiles;
durations read back as 4.0/23.0/75.0 s; and remote rotation trashing the 900×1400 original,
creating a 1400×900 replacement, preserving `localDateTime`, and repointing the local row.

Also worth noting: Immich's search index lags uploads, so freshly uploaded assets do not appear
in `search/metadata` immediately. Delta sync picks them up on a later pass.

### M8 and M9 exercised for real (2026-08-23)

Both were previously implemented but never executed. Running them against the live server found
three more defects, one of which defeated M8's entire purpose.

**Free Up Space emptied the timeline.** `mergeData()` excluded any remote asset whose
`facet_links` row named a local identifier, assuming the local twin would render it. That row
outlives the local file, so once the local copies were deleted the remote asset was filtered out
*and* the local stub was gone — 73 photos vanished from the grid while sitting safely on the
server. Visibility now depends on the local identifiers actually present in the current PhotoKit
fetch (`remoteOnlyStubs(presentLocalIdentifiers:)`), which self-heals for any local deletion.

**Trashed copies counted as backups.** `bulk-upload-check` reports an asset in Immich's trash as
a duplicate; the dedupe step marked the local copy `uploaded` on that basis. The app then
reported "all backed up" while the only server copy awaited permanent deletion. A trashed
duplicate is now left pending. M8 was already safe here by construction — its gate requires a
non-trashed `remote_assets` row — but the backup state and indicator were lying.

**Rotated videos lost their capture date.** The multipart `fileCreatedAt` is honoured only when
the file carries no date of its own. A rotated JPEG keeps its EXIF; a remuxed video does not, so
Immich re-derived the date and the clip jumped to the top of the timeline. Rotation now sets
`dateTimeOriginal` explicitly after upload, covering every media kind.

Confirmed working: M8 freed 14.8 MB across 73 items behind a single system prompt, left the
server untouched at 77 assets, and the photos reappeared as remote-only with cloud badges. M9
rotated both a 4 s and a 23 s clip losslessly — original trashed, 640×480 replaced by 480×640,
capture date preserved — with the rotate controls correctly enabled on video pages.

### First run on real hardware (2026-08-23)

An iPhone 13 on iOS 26.6 found three bugs the simulator could not.

**Rotation failed on every photo** with `PHPhotosError.invalidResource` (3302). The device log
gave it away exactly: `inputUTI=public.heic renderedExt=JPG producedExt=heic`. `ImageRotator`
chose its output container from the *input's* UTI, but iOS asks for a **JPG** rendition of a
HEIC original, and PhotoKit rejects a rendition in any other container.
`PHContentEditingOutput.renderedContentURL` is now the authority: `LocalAssetEditor` derives the
required type from it and passes it to the rotator. The remote upload path still keeps the
source container, since nothing there dictates otherwise. Invisible on the simulator, whose
stock library is JPEG — source and requested type always matched.

**The optimistic rotation zoomed the photo to full size.** `previewRotation` set a transform on
`photoView.imageView`, which is the scroll view's `viewForZooming`; `UIScrollView` implements
`zoomScale` through that same transform, so setting it directly wiped the zoom and snapped the
image to 1:1 with its pixel dimensions. The spin now runs on a separate overlay above the scroll
view, scaled so the rotated image still fits.

**The grid kept the pre-rotation thumbnail.** The diffable data source keys on `AssetID`, which a
rotation does not change, so the diff was a no-op and the cell was never touched — the viewer
looked right only because it re-fetches. `TimelineSnapshot` now carries `reconfiguredIDs` for
items whose contents changed under a stable identity, and the grid calls `reconfigureItems` on
them. Cache invalidation also moved *before* the change is published, so a reconfigured cell
cannot re-request through a cached pre-edit `PHAsset`. The same blind spot would have hidden a
tile gaining or losing its cloud badge after a sync.

### Rotation keeps the original's container (2026-08-23)

An earlier claim in this log — that a JPEG rendition was "PhotoKit's choice, not ours" — was
**wrong**, and the correction matters: it inflated every rotated HEIC by roughly 29% (3.16 MB
original → 4.07 MB rendition, measured on device).

`renderedContentURL` is documented as the rendered output *"in the **default** format"*. Since
iOS 17 the output also exposes `supportedRenderedContentTypes` and `renderedContentURL(for:)`,
so a specific container can be requested. Measured on a real asset:

```
sourceUTI=public.heic  default=public.jpeg  supported=[public.jpeg, public.heic]
```

HEIC was available the whole time; the default simply is not it. `LocalAssetEditor` now prefers
the original's own container whenever `supportedRenderedContentTypes` offers it, falling back to
the default otherwise. Verified end to end with a HEIC placed in the simulator library via
`simctl addmedia`: `rendition type=public.heic`, 2,359 bytes against a 2,801-byte original, and
the image visibly rotated the right way.

Two things this does not change. Rotation still re-encodes rather than flipping an orientation
flag — the deliberate D10 tradeoff that keeps Immich's server-side thumbnails correct. And
because the edit reads the *current* rendition rather than the original, repeated rotations of
one photo still compound generational loss; fixing that means handling our own adjustment data
and rendering from the original each time, which is a separate change. (Made on 2026-12-22:
rotations now add to the photo's edit recipe, §13.5.)

### Why image rotation re-encodes (2026-08-23, corrected)

D10's original rationale — that EXIF-orientation-only flips are "ambiguous across Immich's
thumbnail pipeline" — was **wrong**, and was never tested. Both halves have now been measured.

**Immich honours the orientation flag.** An image uploaded with pixels unrotated and EXIF
orientation 6 came back reported as 1000×1600 (display dimensions, swapped from its 1600×1000
pixels), and the server-generated thumbnail was itself rotated, with the marker band on the
expected edge. A control at orientation 1 was untouched. So the server was never the obstacle.

**PhotoKit forbids it.** Apple's documentation for edited asset content requires that it "must
incorporate (or 'bake in') the intended orientation… the orientation metadata that you write
must declare the 'up' orientation, and the image data must appear right-side up when presented
without orientation metadata." A lossless implementation — `CGImageDestinationCopyImageSource`
copying encoded pixels verbatim and advancing only the flag — was built and measured: PhotoKit
rejected the rendition with `PHPhotosError.invalidResource` (3302) for **both** HEIC and JPEG.
The produced files were valid (unit tests read them back with the correct flag and unchanged
pixel dimensions); PhotoKit simply refuses a rendition that still needs a flag applied.

**The control that isolates it.** Suspecting the rejection might be a malformed file rather than
the flag, the same `CopyImageSource` path was run writing the source bytes *verbatim* — same
mechanism, same format, no orientation change. PhotoKit **accepted** it. Only the flag value
differed between accept and reject, so the file production is sound and the flag is the blocker.

**An unexplained asymmetry, recorded because it is the strongest argument against the above.**
Video rotation here *is* lossless: `VideoRotator` exports with `AVAssetExportPresetPassthrough`
and carries the rotation in the track's `preferredTransform` — container metadata, not pixels —
and PhotoKit accepts that happily (M9, verified on a real server). So PhotoKit does not enforce
"right-side up without metadata" uniformly across media types; it is stricter for images than
for video. No explanation was found for the difference. If someone later finds the image-side
equivalent of a passthrough export, this decision deserves revisiting.

So the re-encode stands, but for the correct reason. The accepted cost is generational loss when
one photo is rotated repeatedly; a single rotation of an untouched original loses one encode.
Accepted deliberately at review: in practice a photo is rotated once or twice, not repeatedly.

**Still open, deliberately not taken here.** Two lossless routes exist and were not pursued:
the *remote* copy could rotate by flag alone, since Immich accepts it, at the price of the two
copies being encoded differently; and a truly lossless *local* rotation would mean abandoning
the content-editing API — losslessly rewriting the flag, creating a new asset, and deleting the
original — which costs the revert-to-original history, the asset's identity, and its album
membership, the same trade already accepted on the Immich side.

### M7 performance pass — measured on hardware (2026-08-25)

Run on an **iPhone 13, iOS 26.6, 2,574-photo library**, over wireless debugging.

| launch | first frame | first content | items |
|---|---|---|---|
| 1 — first after install | 2,829 ms | **2,986 ms** | 2,572 |
| 2 | 122 ms | **249 ms** | 2,574 |
| 3 | 129 ms | **249 ms** | 2,574 |

**P1 holds in the steady state: 249 ms to put 2,574 photos on screen**, inside the 300 ms
budget, painted from the boot cache before PhotoKit or SQLite are touched. That is D19 doing
exactly what it was designed for.

Three honest qualifications.

**The first launch after install misses badly (≈3 s).** Cold dyld caches, no boot cache, and the
first full index build all land at once. It is the least representative launch a user ever
takes, but it is also their *first impression*, and nothing in D19 helps there because the cache
it depends on does not exist yet. Not addressed.

**"First frame" and "first content" are different moments, and only the second one matters.**
`loadBootSnapshot()` is dispatched as a `Task`, so the view is presented before the snapshot is
applied — roughly 122 ms to an *empty* grid, then ~127 ms more before photos appear. An earlier
version of this measurement sampled the item count at `viewDidAppear` and reported `items=0`,
making a working boot cache look broken. `LaunchClock` now reports both, and P1 is judged on
first *content*.

**The 120 Hz scroll budget in §14 P7 was not tested and cannot be, on this device.** An iPhone 13
(non-Pro) has a 60 Hz display. That budget needs ProMotion hardware. Also untested: P2's
new-photo latency, and any measurement on a library far larger than ~2.5 k assets.

Measurements were taken over wireless debugging, which adds some launch overhead; a wired run
would give slightly better and more trustworthy figures.

### The sign-in stall: one sync, three full rebuilds

Signing in to a real server on an iPhone 13 with a 2,652-asset local library "stalled for a few
seconds". Measured on hardware, sign-in itself was never the problem:

| phase | ms |
| --- | --- |
| `auth/login` round trip | 130–176 |
| `fullSync` (one page, 894 assets: net 114–192, SQLite store 167–193) | 316–356 |
| **sign-in total, before the fix** | **692** |

The cost was downstream. `RemoteLibraryService.sync` yields on its change stream **once per page**
plus once at the end, and `TimelineStore.attach` mapped every yield straight onto `refresh()` — a
*full* rebuild. `SettingsViewModel.performSignIn` then called `refresh()` a third time itself. So
one sign-in produced three complete rebuilds of the timeline, each one re-enumerating the entire
photo library and all producing an identical 2,652-item index.

Phase-timing a rebuild showed where that lands:

```
rebuildIndex took 394 ms (remote 41, photokit 348, merge 5) (2652 items)   cold
rebuildIndex took 127 ms (remote 41, photokit  83, merge 2) (2652 items)   warm
```

**PhotoKit enumeration is ~88 % of a rebuild.** The redundant rebuilds were almost pure wasted
re-enumeration, serialised on the `TimelineStore` actor, interleaved with diffable-snapshot applies
on the main thread — which is what the user actually felt.

This was a violation of D20 hiding in plain sight: the incremental `applyChange` path existed and
was correct, but the remote-change path never used it and took the `refresh()` fallback every time.

**Fix.** `scheduleRemoteRefresh` coalesces the stream through a single drain task: yields set a
flag, the drain sleeps 250 ms so a burst accumulates, then pays for one rebuild. Changes arriving
*during* a rebuild re-arm the flag and get their own pass, so a long multi-page sync still updates
progressively instead of showing nothing until the end.

Two attempts were needed, and the first one is the instructive one:

1. A trailing-edge debounce keyed on a burst-start timestamp. It cut three rebuilds to two. The
   hole: `refresh()` cancelled the pending task but left the timestamp set, so a later yield
   compared against a stale window, decided it had waited long enough, and took an *uncancellable*
   immediate path. Timestamps plus cancellation gave more states than the logic actually handled.
   The flag-and-drain version has no timestamp and nothing to cancel.
2. Even with correct coalescing it stuck at two rebuilds, because `performSignIn`'s explicit
   `refresh()` **races the stream it duplicates**: the end-of-sync `yield()` is delivered through
   the `AsyncStream` asynchronously and arrived *after* the refresh had run, re-arming the
   coalescer. Deleting the explicit call fixed it. When an `AsyncStream` already reports an event,
   a direct call alongside it is not belt-and-braces — it is a second, unordered source.

Verified on the device: **one** rebuild per sign-in, and sign-in total 692 ms → **471 ms**.

**Not covered by a test.** `TimelineStore` binds PhotoKit and the concrete `RemoteLibraryService`
actor directly, so there is no seam to inject a fake change stream and count rebuilds. The fix was
verified by instrumented runs on hardware, not by the suite. A protocol seam for the remote library
would make the coalescer testable and is worth doing before this logic is changed again.

**Tooling note.** `Log.device` now stamps each line with elapsed time since process start.
`devicectl --console` output carries no timestamps, and without them a capture cannot tell work
that is slow from work that merely happens later — which is the entire question when chasing a
stall. A temporary main-thread watchdog (a background thread timing how long `DispatchQueue.main`
takes to service a ping) was used to confirm the UI never hard-blocked for seconds; the worst
single block was 467 ms, around sign-*out*. It was removed before committing.

### Sign-in flow, OAuth and API keys (2026-09-23)

The settings form's three list cells became a full-screen, three-page flow (§13.4), and D7 grew
OAuth and API-key sign-in. Every public endpoint and both OAuth DTOs were checked against the
local v3.1.0 server's `/api/spec.json` and its compiled `auth.service.js`, not assumed.

* **The version gate moved before sign-in.** `server/version` is public (verified: 200 without a
  token, `{"major":3,"minor":1,"patch":0,"prerelease":null}`), so the D8 gate now runs while
  the user types the address; `server/about` is no longer needed for sign-in at all.
* **OAuth reuses Immich's own redirect, `app.immich:///oauth-callback`.** The server
  special-cases that exact string (swapping in the admin's `mobileRedirectUri` when the
  mobile override is on), and admins already register it with their provider for the official
  app. State and the PKCE verifier are generated on the device and sent in the callback body;
  the server otherwise falls back to cookies.
* **Auto-launch must start from a settled page.** Starting `ASWebAuthenticationSession` from
  the credentials page's `onAppear` or `.task`, i.e. during the push, failed with error 2
  (`presentationContextNotProvided`); the identical call from a button on the settled page
  succeeded. Auto-launch therefore fires from page 1's Continue tap.
* **Provider redirects are form-encoded.** A declined sign-in showed "User+declined":
  `URLComponents` decodes by RFC 3986 and leaves `+` alone, but RFC 6749 redirects use
  `application/x-www-form-urlencoded`. `formDecodedQuery` decodes them properly.
* **Only the primary action is pinned above the keyboard.** With the OAuth and API-key
  alternatives pinned too, the password field sat entirely behind them.

**Found alongside: remote deletes never sent credentials.** `ImmichClient.deleteAssets` built its
request without an `Authorization` header; the live server answers that with 401 (verified), so
remote delete and the trash step of remote rotation could not have succeeded. Fixed and pinned
by a test.

`Tools/mock_immich.py` had drifted from the real server in ways that would hide exactly these
bugs — unauthenticated `server/about`, any password accepted, no `sync/stream` — and now mirrors
it, plus a stand-in OAuth provider (`--oauth`, `--no-password-login`, `--oauth-auto-launch`) that
checks state and the PKCE challenge the way the real server does, and `--expire-sessions` for the
re-sign-in path. All three methods, cancel/decline, expiry and re-sign-in were driven in the
simulator against it; probing and the password/API-key rejection paths against the real server.

**Not yet verified:** OAuth against a real identity provider. The local server has OAuth
disabled and changing that needs admin access; the mock follows the server's source, but per
AGENTS.md a mock cannot falsify its own assumptions. Try it against a real Authelia/Authentik/
Keycloak setup before relying on it.

### D14 deviation: `NSAllowsArbitraryLoads` unconditionally

Sign-in to a LAN Immich server over plain HTTP failed on a real device. D14 planned to add
`NSAllowsArbitraryLoads` only behind a user acknowledgement, but ATS is a static Info.plist
setting and cannot be toggled at runtime, so the gate can only live in the UI
(`ImmichAuthSession.isInsecureNonLocal` still drives the warning). `NSAllowsLocalNetworking` was
removed rather than kept alongside: iOS ignores `NSAllowsArbitraryLoads` when it is present.

### The post-delete freeze: a 70k-item grid snapshot (2026-09-23)

Deleting a photo froze the UI for 4–5 s on an iPhone 13 signed in to a 70,831-asset library.
A main-thread watchdog measured two consecutive blocks of ~3.1 s; the delete itself (PhotoKit
~1 s including the system prompt, Immich HTTP ~80 ms) was not the problem.

* **Every grid update rebuilt its diffable snapshot, and that costs ~3 s at this size.** The
  cost is per `appendItems(_:toSection:)` *call*, not per item: 4,048 day sections took
  ~2,800 ms, the same 70k items appended in one call 60 ms. `Int` identifiers only reduced it to
  1,100 ms, and interleaving `appendSections`/`appendItems` did not help. Editing the live
  snapshot is cheap (`dataSource.snapshot()` ~0 ms, one `deleteItems` ~20 ms), so the grid now
  patches small deltas into the existing snapshot (`GridViewController.patch`) and verifies the
  result against the target, falling back to a full build when it differs.
* **One delete published two snapshots.** `deleteRemote` yields on the remote change stream,
  whose full rebuild produced an identical index and published it anyway. Rebuilds now publish
  only when the index or provenance actually changed.
* **That check could never pass**, because `AssetStub`'s synthesized `==` compared its NaN
  "no location" coordinates with `==`, and `.nan != .nan`. 7,690 stubs were unequal to
  themselves, which also violated `Hashable`. Equality and hashing now treat two NaNs as equal.

Result on the same phone: a delete blocks the main thread for ~370 ms (patch ~85 ms, the rest
UIKit's animated apply), down from ~6.3 s; a new photo arriving costs ~500 ms; and the
boot-cache→live handover at launch dropped from 3.4 s to 113 ms.

**First paint** had nothing to patch and still built the whole snapshot on the main thread (~3 s).
It now applies the newest 1,000 items at once (11 ms) and builds the full snapshot on a
background task (~3.1 s, measured off the main thread), then patches it to whatever the timeline
became meanwhile and applies it (~340 ms). While that build runs the grid's `timeline` is the
prefix itself, so every index-path lookup matches what is drawn; the viewer and search read the
full timeline, which shares the prefix's index paths.

Regrouping and bulk changes (more than a patch covers) take the same background path, but keep
the current grid on screen, frozen, rather than a prefix, and on swapping in the new snapshot
scroll so the item that was at the top of the screen stays where it was. Leaving search patches
the timeline snapshot saved when search began (~390 ms including the reload), and falls back to
the prefix path only when more than 500 items changed during the search. Measured on the same
iPhone 13: regrouping blocks the main thread for 117–325 ms instead of ~3 s.

### The map at 63k located photos (2026-09-23)

One annotation per photo meant MapKit asked for 63,139 annotation views on opening the map
(1.9 s, followed by a 2.3 s block, on an iPhone 13) and blocked for up to 7.4 s while zooming,
with a continuous 100–300 ms stutter during pans. The map now shows one dot per dot-sized
screen cell (§20.3): 40–600 annotations, updated in ≤ 25 ms after each movement. Opening the
map takes 68 ms and the worst block while zooming is ~200 ms.

**An `MKOverlay` drawing every dot was tried first and rejected on measurement.** It removed
the per-dot views, but MapKit renders overlay tiles at whole zoom levels and scales them in
between: the same dot measured 30, 41 and 58 px across one zoom level, where the annotation
views hold 9 pt at every zoom. (Its size also needed `contentScaleFactor`: `zoomScale` alone
drew dots a third of their size on a 3× screen.)

The grid half then filtered and rebuilt its snapshot on the main thread per region change,
110–200 ms for a region of ~50k photos. Filtering and building now run off the main thread
(54–71 ms there), and a result for a region the map has already left is dropped. What remains on
the main thread is UIKit's reload: 56–124 ms for ~50k photos, 11–37 ms zoomed in.

### New photos took ~2 s to appear at launch (2026-09-26)

A photo taken while the app was closed appeared ~2 s after the first frame. Measured on the
iPhone 13 (70,842-item timeline, 70,833 cached server rows): the grid applied the live snapshot
in 3 ms. The time went into the rebuild behind it, which is also the first moment launch looks
at PhotoKit at all:

```
rebuild remote=1397 photokit=197 merge=107 ms   (first, database cold)
rebuild remote=1960 photokit=133 merge=76  ms   (identical index)
rebuild remote=848  photokit=136 merge=118 ms   (identical index)
```

Reading every server row from SQLite (`mergeData`) is most of each rebuild. It was 41 ms at
894 rows, so this came with the large library rather than the recent threading work.

* **D19 gains a local catch-up.** The boot cache (format v3) now carries PhotoKit's persistent
  change token, taken just before the enumeration it came from. Launch replays
  `fetchPersistentChanges(since:)` onto the cached index before the full rebuild: 13 ms on the
  phone with nothing to replay, and 21 ms in the simulator to apply a photo added while the
  app was closed, which appeared before the rebuild started. A removed photo that has a server
  copy is left for the rebuild, which alone knows the server copy's id. An expired token
  falls back to the rebuild.
* **The PhotoKit observer is registered before the rebuild's enumeration**, not after it,
  which closes a window where a change made during the enumeration went unseen until the next
  rebuild.
* **Two of the three launch rebuilds found nothing.** `syncStream` signalled a change after
  every sync, even an empty one, and a sync ran both from scene activation and from the
  startup sequence. It now signals only when rows changed, and scene activation defers to the
  startup sequence's own sync. On the phone, launch now does one rebuild.

**Follow-up: the server rows are cached between rebuilds.** `TimelineStore` keeps the server
stubs in memory, and `RemoteLibraryService.changes` now says what changed
(`RemoteChange.assets(ids)`, `.links`, `.all`), so a rebuild re-reads only the named rows.
Links (~3k complete pairs) are re-read on every rebuild, filtered in SQL rather than in Swift.
That keeps them correct without tracking each one. The full read selects only the columns a
stub needs, instead of decoding whole records and their EXIF JSON. On the iPhone 13:

| | before | after |
|---|---|---|
| full server read, 70,833 rows | 848–1,397 ms | 511–639 ms |
| read after a one-asset change | a full read | 65 ms + links 30 ms |
| rebuild after a server change | ~1.1–2.2 s | 256–266 ms |

The one-asset case was driven by a temporary hook that reported a fake change, since no real
server change could be made from the bench. Measured separately afterwards, its 65 ms was
almost all in memory: the SQLite row read took 0.2–0.4 ms, `update`'s `removeAll` 22 ms,
`insert`'s whole-index `Set` 21–24 ms, and a copy-on-write copy of the 70k array ~17 ms in
four of six runs. (The first version of this entry stated that split before it had been
measured.)

Three things this depends on:

* **Every writer must report.** `SyncEngine` wrote `facet_links` without telling anyone, and
  the timeline only saw those writes because every sync used to force a rebuild. It now calls
  `facetLinksDidChange()` after a round that linked anything. Rotation and edit retries report
  both ids from `repointAfterRotation`, where they all end.
* **The stream is unbounded.** It kept only the newest event, which was harmless when events
  carried nothing. Now a dropped event would leave stale rows in memory until relaunch.
* **Loads run one at a time, and `.all` bumps a generation.** Otherwise two reads of the same
  row could land out of order, or a load that started before a wipe could store what it read.

**Follow-up: server changes are applied to the timeline directly.** Even with cached rows, a
server change still rebuilt the whole timeline, about 300 ms on the iPhone 13: remote 102–147,
PhotoKit re-enumeration 80–91, merge 66–71, compare and emit 7 ms. None of that is needed to
change one asset. `RemoteMergeState` now holds the server half of the merge (rows, links and
an id lookup), and for the assets a change names, `patch` reconciles the timeline to what a
rebuild would give. It finds each item by binary search on its capture date
(`TimelineIndex.position(of:capturedAt:)`), so no pass hashes the whole index. A local twin's
date comes from a PhotoKit fetch of just those identifiers. Changes over 200 assets, a wipe
(`.all`) and a timeline not yet live still rebuild.

* **Held to the rebuild by a test.** The rebuild's merge moved into
  `RemoteMergeData.merged(withLocal:)`. `RemoteMergeStateTests` applies 40 seeded sequences of
  row and link changes and compares `patch` against a fresh merge after every step. Two
  deliberately broken patches (a local badge never flipped, a server copy shown despite its
  twin) each made it fail before it was trusted.
* **The links lookup was a table scan.** `facet_links` had no index on `immich_id`, so looking
  up one asset's link took 4.5–30 ms (`EXPLAIN QUERY PLAN`: `SCAN facet_links`). Migration
  `v5-links-by-immich-id` adds the index, and the lookup now takes 0.1–1.5 ms. Sync, delete
  and rotation filter on that column too.
* **Measured on the phone.** A visible change was driven end to end by temporarily trashing,
  then restoring, one server-only row in the local cache. The timeline went from 70,842 to
  70,841 items and back with no rebuild, and matched a fresh merge afterwards. Store-side work
  per change is 1–17 ms, mostly the PhotoKit fetch.
* **What remains is the grid.** Applying that one-item snapshot blocked the main thread for
  353–382 ms: the diffable-snapshot path at 70k items (see the post-delete freeze entry
  above). It is now the largest cost between a server change and the screen, ahead of the
  250 ms coalescing debounce.
* **Launch pays ~45 ms more** to build the id lookup for 70k rows. That rebuild is no longer
  on the path to a new photo appearing (see the local catch-up above).

### The grid's share of a one-photo change (2026-09-26)

With the store applying server changes directly, the grid became the main cost between a
server change and the screen. Split on the iPhone 13 at 70,842 items, over eight one-photo
changes driven by trashing and restoring one row in the local cache:

| main-thread step | ms |
|---|---|
| `dataSource.snapshot()` | 0–8 |
| `GridViewController.patch` | 105–153 |
| UIKit `dataSource.apply(animatingDifferences: true)` | 223–242 |
| `selection.retain`'s 70k-id `Set` (status and scrubber ~0) | 22–30 |

* **The selection set is built only when something is selected.** `retain` already returned
  early otherwise, but its caller built the set first.
* **`patch` runs off the main thread.** `timeline` keeps describing what the data source shows
  until the patch lands, so index-path lookups stay in step with the screen. The newest store
  snapshot waits in `patchTarget`. One patch runs at a time. A finished one is applied even if
  newer snapshots arrived meanwhile, then the next chases the latest, so a steady stream of
  updates cannot hold the screen back. Anything else that writes the data source bumps
  `patchGeneration` first, so a patch computed against the old contents is dropped. Entering
  search also promotes the pending target to `timeline`.

Measured with a main-thread watchdog over four changes: the block per change fell from 354–435
ms to **220–246 ms**, almost all of it UIKit's animated apply. `patch` now takes 105–125 ms in
the background. What is left is UIKit diffing 70k string identifiers. Integer identifiers, or
batch updates driven by the store's own delta, are the next options.

### Server-requested sync resets were ignored (2026-10-04)

Immich v3.2.4 (`SyncService.streamInternal`) answers a stream with a lone
`{"type":"SyncResetV1","ack":"SyncResetV1|reset"}` line, and nothing else, when the session has
a pending reset or when its `SyncCompleteV1` checkpoint is more than 30 days old. The audit
tables that produce `AssetDeleteV1` are pruned after 30 days, so a delete older than that can
never be reported. `syncStream` treated the line as unknown and acked it, which reset the
session's progress server-side, but kept the local rows. A photo hard-deleted on the server while
the app went unused for a month stayed in the grid indefinitely.

* **The reset line triggers a `reset: true` replay in the same call**, and the replay replaces
  the cache: in one transaction, every `remote_assets` row, all partner data (§22) and the
  server half of every `facet_links` row are cleared (as `wipe` does), then the replay is
  applied. The replay resends partner shares and their assets too, since `reset: true` drops
  every checkpoint. A failed or
  cancelled replay leaves the old cache in place. The grid never sees it empty.
* **Every `reset: true` replay replaces the cache, including the one sign-in asks for.** A replay
  lists every asset the server still has, but only the deletes still in its audit table. Merging
  it would keep the same stale rows.
* **The `SyncResetV1` line is never acked.** In `setAcks` that ack calls `resetSyncProgress`,
  which is also what `reset: true` does on the stream request. Acking it after the replay would
  delete the checkpoints the replay had just acked, so the next sync would replay everything again.
* **Unlike `wipe`, backup state, `kv` and pending edits are kept.** It is the same server and
  account. Resetting `uploaded` rows to `pending` would re-upload any photo the user deleted on
  the server, the opposite of what they asked for. The ordinary `AssetDeleteV1` path does not
  touch backup state either.

`SyncResetTests` covers the replay and the control (an incremental sync leaves rows it was not
told about), plus a failed replay. With the reset handling disabled, all but the control fail.
`Tools/mock_immich.py --sync-reset` reproduces the server's state machine: every stream gets the
reset line until a `reset: true` stream or a reset ack clears it. Not yet run against a real
server, which needs a session left idle for 30 days or an admin-side reset.

### Uploads moved to a background `URLSession` (2026-10-17)

D12 always called for one, and `SyncEngine`'s doc comment said uploads used one, but the
transport was `URLSession.shared.upload(for:fromFile:)`: an ordinary in-process request, cut
off whenever the app was suspended. `BackgroundUploader` now owns the background session.

* **Everything an outcome needs travels with the task.** iOS may report a completion to a
  later process than the one that queued the upload, relaunched in the background for the
  purpose. The `Ticket` (local identifier, checksum, body file, modification date at export)
  is JSON in `taskDescription`, and `SyncEngine.record` does the bookkeeping that used to
  follow the `await`.
* **`AppEnvironment` is built by the app delegate**, in `didFinishLaunching`, not as the
  app's `@StateObject`. A background launch connects no scene, and the session's events and
  the BGTask handlers need the engine to exist then.
* **Queued, not one at a time.** Up to 8 uploads or 1 GB of bodies are queued at once,
  always at least one. iOS waits longer before each background relaunch it makes to report a
  completion, so a one-at-a-time queue would crawl in the background. Each finished upload
  starts a run to refill the queue, except after a failure, so a server refusing uploads does
  not burn through every item's retries in seconds.
* **Bodies live in Application Support/PendingUploads**, not the temporary directory, which
  iOS may clear while the app is not running. Bodies with no live task are swept at the start
  of each run. `uploading` rows are returned to the queue only when the daemon holds no
  transfer for them; before, every run start reset them all.
* **Turning off mobile data, turning off backup, or signing out cancels queued transfers.**
  Each one carries the permission and credential it was queued with.
* **Background wakes:** `BGAppRefreshTask` (`fetch` mode) for short wakes that queue new
  photos; a continued-processing "Back Up Now" in Settings; and `beginBackgroundTask` when
  the app leaves the screen mid-run. `BackgroundTaskRegistrar` now registers several
  identifiers.

**Not adopted: PhotoKit's background resource upload extension** (iOS 26.1;
`PHBackgroundResourceUploadJobExtension` from iOS 27). The system uploads the resource's raw
bytes as the request body, while Immich's `POST /api/assets` takes only multipart, and
Immich's resumable-upload work (immich-app/immich#22385) is unmerged as of this date. YAIIU,
an Immich client that ships the extension, requires its users to run a converting proxy
in front of the server. The extension's Info.plist also needs a fixed
`BackgroundUploadURLBase` "for network access validation". YAIIU sets it to
`https://github.com` while uploading elsewhere, so how strictly it is checked is unknown.
Revisit if Immich ships a raw or resumable upload endpoint.

Not yet run on a simulator or device: written in an environment without Xcode. Before
believing it, check against `Tools/mock_immich.py`: uploads finish after the app is
backgrounded; killing the app mid-queue and relaunching neither loses nor duplicates rows;
Back Up Now's Live Activity counts down; and a background relaunch records outcomes.

### Notes for later milestones

* `GridLayoutProvider` sizes tiles by giving the item `fractionalWidth(1/columns)` and
  letting the group repeat it. `repeatingSubitem:count:` was tried first and does **not**
  constrain width — a lone item in a section stretches to the full row. Do not "simplify"
  it back.
* `BootCacheTests.testLargeIndexRoundTripStaysWithinLaunchBudget` currently asserts a
  loose 1 s ceiling for a 200k-stub decode. Tighten it against a real device measurement
  during the M7 Instruments pass (P7); a 200k index is ~14 MB on disk and decode is on
  the critical path to first frame.
* Verifying UI changes from screenshots alone has already produced one phantom bug and one
  mis-aimed tap in this repo. See [AGENTS.md](AGENTS.md) — get a non-visual reading (accessibility
  tree, runtime frame log, `Tools/pixelprobe.swift`) before changing layout code.
* `TimelineStore.rebuildIndex()` has the M5 merge point marked: remote stubs join the
  array there, before `index.replaceAll`.
* `StartupSequencer.runStartupSequence()` has the M5 (`deltaSync`) and M6 (`SyncEngine.kick`)
  hook points marked in order.
