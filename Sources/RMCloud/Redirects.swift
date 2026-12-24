// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation
import RedactLog

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// What happens to a redirect before this client follows it.
///
/// `URLSession` follows one on its own and only shows the delegate the request
/// it is about to send. One header must not go with it: the user token. A blob
/// request is answered by storage, and storage is entitled to hand back a
/// signed URL on a host that is not reMarkable's — at which point a `Bearer`
/// for the reMarkable cloud would be presented to whoever answers there. The
/// token is the credential this whole package exists to keep in one place, and
/// a redirect is the one route by which it can leave without anybody choosing
/// to send it.
///
/// So: the header is dropped the moment the hop changes scheme, host or port,
/// and kept when it does not — a request that redirects inside its own origin
/// is still the same conversation, and stripping it there would turn an
/// ordinary hop into a 401.
///
/// A rule apart from the delegates that apply it, because the delegates need a
/// live `URLSession` and a server to reach at all, and this is the half where a
/// mistake is a leaked token rather than a wrong answer.
enum Redirects {
    /// The header in question, spelled the way this package sets it.
    static let authorization = "Authorization"

    /// The redirect as it may be sent — the request the loading system built,
    /// minus the token when the hop leaves the origin it started from — or
    /// `nil` when it may not be followed at all.
    ///
    /// Two hops are refused outright, because stripping a header does not make
    /// them safe. One from HTTPS (or WSS) to plain HTTP (or WS) sends whatever
    /// is left of the request in the clear. One that leaves the origin with a
    /// method other than GET or HEAD — a 307 or 308 keeps the method and the
    /// body — would carry the body there, and the bodies this client sends are
    /// documents and the one-time code. Refused, the redirect's own answer
    /// comes back to the caller as the HTTP status it was.
    ///
    /// `previous` is where the redirecting answer came from. `nil` means the
    /// response named no URL of its own, which is not a state this protocol
    /// produces — and an origin nobody can name is not one we can call the
    /// same, so the token comes off.
    static func following(_ redirect: URLRequest, from previous: URL?) -> URLRequest? {
        if isSecure(previous), !isSecure(redirect.url) {
            return nil
        }

        let staying = sameOrigin(previous, redirect.url)
        let method = redirect.httpMethod?.uppercased() ?? "GET"

        if !staying, !["GET", "HEAD"].contains(method) {
            return nil
        }

        guard redirect.value(forHTTPHeaderField: authorization) != nil else { return redirect }

        guard staying else {
            var stripped = redirect
            stripped.setValue(nil, forHTTPHeaderField: authorization)
            return stripped
        }

        return redirect
    }

    /// The redirect as it may be sent once the loading system has had its say.
    ///
    /// The loading system builds the redirect request itself, so a delegate is
    /// handed one whose `Authorization` is already gone. "Kept inside the
    /// origin" therefore has to mean put back, not left alone — and *which*
    /// origin is the one the task started from, never the hop before it. A
    /// chain is what tells the two apart: a second hop that stays on the host
    /// the first hop was sent to is same-origin with the hop before it, and
    /// still not ours.
    static func carryingToken(
        _ following: URLRequest,
        startedAt original: URL?,
        token: String?
    ) -> URLRequest {
        guard sameOrigin(original, following.url),
            following.value(forHTTPHeaderField: authorization) == nil,
            let token
        else { return following }

        var restored = following
        restored.setValue(token, forHTTPHeaderField: authorization)
        return restored
    }

    /// One hop, as every delegate in this package takes it: the rule about the
    /// origin first, then the token put back where it belongs.
    ///
    /// A function of its own, and not three lines inside `followRedirect`,
    /// because the wiring is the half that leaks: a rule that compares against
    /// `previous` is wrong however right `carryingToken` is, and only a test
    /// that drives a real chain can tell the two apart.
    ///
    /// `nil` when `following` refuses the hop.
    static func followed(
        _ redirect: URLRequest,
        from previous: URL?,
        startedAt original: URLRequest?
    ) -> URLRequest? {
        guard let allowed = following(redirect, from: previous) else { return nil }

        return carryingToken(
            allowed,
            startedAt: original?.url,
            token: original?.value(forHTTPHeaderField: authorization)
        )
    }

    /// Whether the URL's scheme is an encrypted one: `https`, or `wss` for a
    /// web socket handshake. `nil` is not, so a hop from an unnamed origin is
    /// never read as a downgrade.
    private static func isSecure(_ url: URL?) -> Bool {
        guard let scheme = url?.scheme?.lowercased() else { return false }

        return handshakeScheme(scheme) == "https"
    }

    /// Whether two URLs are the same origin: scheme, host and port, with the
    /// scheme's default port standing in for one nobody wrote down — so that
    /// `https://host` and `https://host:443` are not told apart.
    ///
    /// Case is folded on the scheme and the host because neither is
    /// case-sensitive, and a redirect that only changes the spelling of a
    /// hostname is not a redirect to somewhere else.
    static func sameOrigin(_ one: URL?, _ other: URL?) -> Bool {
        guard let one, let other,
            let scheme = one.scheme?.lowercased(),
            let otherScheme = other.scheme?.lowercased(),
            let host = one.host()?.lowercased(),
            let otherHost = other.host()?.lowercased()
        else { return false }

        let transport = handshakeScheme(scheme)

        guard transport == handshakeScheme(otherScheme), host == otherHost else { return false }

        let impliedPort = defaultPort(for: transport)
        return (one.port ?? impliedPort) == (other.port ?? impliedPort)
    }

    /// Map a web socket scheme to the HTTP scheme used for origin comparison.
    ///
    /// A WebSocket handshake redirect can spell its origin using either URL scheme.
    private static func handshakeScheme(_ scheme: String) -> String {
        switch scheme {
        case "wss": return "https"
        case "ws": return "http"
        default: return scheme
        }
    }

    /// The default port of an HTTP scheme, `nil` for any other.
    private static func defaultPort(for scheme: String) -> Int? {
        switch scheme {
        case "https": return 443
        case "http": return 80
        default: return nil
        }
    }
}

/// The whole of what every delegate in this package does with a redirect: write
/// it down, take the token off it when it leaves the origin, and let it go.
///
/// One function because there are three delegates — the small requests, the
/// downloads and the uploads — and each of them followed redirects by handing
/// the request straight back. Three copies of a rule about credentials is three
/// places for it to stop being true.
func followRedirect(
    _ response: HTTPURLResponse,
    to request: URLRequest,
    on task: URLSessionTask
) -> URLRequest? {
    let original = task.originalRequest

    // The registration body contains the one-time code. Stripping a header cannot protect it.
    if ProtocolRequest.isCredentialExchange(original?.url),
        !Redirects.sameOrigin(original?.url, request.url)
    {
        return nil
    }

    guard
        let following = Redirects.followed(
            request,
            from: response.url ?? task.currentRequest?.url,
            startedAt: original
        )
    else {
        Log.cloud.notice(
            "redirect to \(request.url?.host() ?? "elsewhere", .public) refused: it would leave the origin with a body, or leave HTTPS"
        )
        WireLog.redirected(from: response, to: request, origin: original?.url)
        return nil
    }

    if following.value(forHTTPHeaderField: Redirects.authorization)
        != request.value(forHTTPHeaderField: Redirects.authorization)
    {
        // Worth a line even though nothing failed: the hop is invisible
        // otherwise, and a request that arrives without a token is answered
        // 401 by whoever expects one.
        Log.cloud.debug(
            "redirect leaves the origin: the token is not carried to \(following.url?.host() ?? "elsewhere", .public)"
        )
    }

    WireLog.redirected(from: response, to: following, origin: original?.url)
    return following
}
