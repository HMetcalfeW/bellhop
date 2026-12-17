import Foundation

/// What Bellhop accepts as an ntfy server and access token, in one place so pairing, the saved
/// record and the transport cannot disagree about a value.
enum NtfyServer {
    /// An `https` address with a host. This is all the transport needs to talk to a server.
    static func isSecure(scheme: String?, host: String?) -> Bool {
        scheme?.lowercased() == "https" && !(host ?? "").isEmpty
    }

    /// A server address as stored and shown: secure, with no credentials, query or fragment.
    static func isPlain(_ parts: URLComponents) -> Bool {
        isSecure(scheme: parts.scheme, host: parts.host)
            && parts.user == nil && parts.password == nil && parts.query == nil && parts.fragment == nil
    }

    /// No token, or one made only of printable ASCII without spaces: it goes into a header.
    static func isValidToken(_ token: String?) -> Bool {
        token?.utf8.allSatisfy { (0x21...0x7E).contains($0) } ?? true
    }
}
