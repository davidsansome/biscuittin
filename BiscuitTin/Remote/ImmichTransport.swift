import Foundation

/// How the app's requests to Immich are sent.
///
/// Cookies are off. Immich sets a session cookie at password and OAuth sign-in, and checks it
/// before the credential in the header. Kept in shared storage it outlived Sign Out, so a later
/// sign-in to the same server with an API key could act as the previous account.
enum ImmichTransport {
    static let session = URLSession(configuration: withoutCookies(.default), delegate: RedirectGuard(),
                                    delegateQueue: nil)

    static func withoutCookies(_ configuration: URLSessionConfiguration) -> URLSessionConfiguration {
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        return configuration
    }

    /// Deletes cookies stored by earlier versions, and refuses new ones: AVFoundation plays videos
    /// through the shared store. Nothing else in the app needs it. Web sign-in runs in
    /// `ASWebAuthenticationSession`, which has its own.
    static func closeCookieStore(_ storage: HTTPCookieStorage = .shared) {
        storage.cookieAcceptPolicy = .never
        storage.cookies?.forEach(storage.deleteCookie)
    }
}

/// Keeps credentials from following a redirect to another host. `URLSession` drops
/// `Authorization` by itself, but not a header it does not know, such as `x-api-key`.
///
/// Backup uploads and video playback are not covered: background sessions never ask their
/// delegate about redirects, and AVFoundation makes its own requests.
final class RedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(Self.request(request, redirectedFrom: response.url))
    }

    static func request(_ request: URLRequest, redirectedFrom source: URL?) -> URLRequest {
        guard !keepsCredentials(from: source, to: request.url) else { return request }
        var stripped = request
        for field in ["x-api-key", "Authorization"] { stripped.setValue(nil, forHTTPHeaderField: field) }
        return stripped
    }

    /// The same host and port, or an upgrade from HTTP to HTTPS on that host, where the port may
    /// change: `http://nas:2283` to `https://nas`.
    static func keepsCredentials(from source: URL?, to target: URL?) -> Bool {
        guard let source, let target, let host = source.host?.lowercased(), !host.isEmpty,
              host == target.host?.lowercased() else { return false }
        switch (source.scheme?.lowercased(), target.scheme?.lowercased()) {
        case ("http", "https"): return true
        case ("http", "http"): return (source.port ?? 80) == (target.port ?? 80)
        case ("https", "https"): return (source.port ?? 443) == (target.port ?? 443)
        default: return false
        }
    }
}
