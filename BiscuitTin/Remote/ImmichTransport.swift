import Foundation

/// How the app's requests to Immich are sent.
///
/// Cookies are off. Immich sets a session cookie at password and OAuth sign-in, and checks it
/// before the credential in the header. Kept in shared storage it outlived Sign Out, so a later
/// sign-in to the same server with an API key could act as the previous account.
enum ImmichTransport {
    static let session = URLSession(configuration: withoutCookies(.default))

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
