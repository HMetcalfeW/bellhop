import Foundation

/// One song from Apple's public iTunes Search API, with its 30 s preview.
struct PreviewTrack: Identifiable, Equatable {
    let id: Int; let title: String; let artist: String; let album: String?
    let durationMs: Int?; let previewURL: URL; let storeURL: URL?
}

typealias HTTPFetch = (URLRequest) async throws -> (Data, URLResponse)

enum PreviewError: Error, Equatable {
    case offline, rateLimited, http(Int), badResponse, badHost, tooLarge
}

/// Searches Apple's catalog for previews. Requests carry only the search term and fixed
/// parameters: no identifiers, no `country`, no cookies, no cache.
struct MusicPreviewSearch {
    static let maxTermLength = 200
    static let maxDownloadBytes = 4 * 1024 * 1024
    static let userAgent = "Bellhop"
    static let acceptLanguage = "en-us"

    private let fetch: HTTPFetch

    init(fetch: @escaping HTTPFetch = MusicPreviewSearch.live) {
        self.fetch = fetch
    }

    // MARK: Requests

    static func searchRequest(term: String, limit: Int = 25) -> URLRequest? {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maxTermLength else { return nil }
        return request(path: "/search", items: [
            ("term", trimmed), ("media", "music"), ("entity", "song"),
            ("limit", String(min(max(limit, 1), 200))),
        ])
    }

    static func lookupRequest(isrc: String) -> URLRequest? {
        let code = isrc.replacingOccurrences(of: "-", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard code.count == 12, code.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        return request(path: "/lookup", items: [("isrc", code), ("entity", "song")])
    }

    /// `URLComponents` leaves `&`, `+` and `=` alone in a query value, so values are encoded here.
    private static let queryAllowed = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    private static func request(path: String, items: [(String, String)]) -> URLRequest? {
        var c = URLComponents()
        c.scheme = "https"
        c.host = "itunes.apple.com"
        c.path = path
        var query: [URLQueryItem] = []
        for (name, value) in items {
            guard let encoded = value.addingPercentEncoding(withAllowedCharacters: queryAllowed) else { return nil }
            query.append(URLQueryItem(name: name, value: encoded))
        }
        c.percentEncodedQueryItems = query
        guard let url = c.url else { return nil }
        return fixedHeaders(URLRequest(url: url))
    }

    private static func fixedHeaders(_ request: URLRequest) -> URLRequest {
        var r = request
        r.httpMethod = "GET"
        r.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        r.setValue(acceptLanguage, forHTTPHeaderField: "Accept-Language")
        return r
    }

    // MARK: Parsing

    static func parse(_ data: Data) throws -> [PreviewTrack] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = root["results"] as? [Any] else { throw PreviewError.badResponse }
        return results.compactMap { ($0 as? [String: Any]).flatMap(track(from:)) }
    }

    private static func track(from d: [String: Any]) -> PreviewTrack? {
        if let wrapper = d["wrapperType"] as? String, wrapper != "track" { return nil }
        if let kind = d["kind"] as? String, kind != "song" { return nil }
        guard let id = (d["trackId"] as? NSNumber)?.intValue,
              let title = d["trackName"] as? String, !title.isEmpty,
              let artist = d["artistName"] as? String,
              let preview = (d["previewUrl"] as? String).flatMap(URL.init(string:)) else { return nil }
        return PreviewTrack(
            id: id, title: title, artist: artist,
            album: (d["collectionName"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            durationMs: (d["trackTimeMillis"] as? NSNumber)?.intValue,
            previewURL: preview,
            storeURL: (d["trackViewUrl"] as? String).flatMap(URL.init(string:)))
    }

    /// Only Apple's own hosts, over https, are ever fetched for audio.
    static func isAllowedHost(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443,
              let host = url.host?.lowercased() else { return false }
        return host.hasSuffix(".apple.com") || host.hasSuffix(".mzstatic.com")
    }

    // MARK: Network

    /// An unusable term sends nothing and finds nothing.
    func search(_ term: String) async throws -> [PreviewTrack] {
        guard let request = Self.searchRequest(term: term) else { return [] }
        return try Self.parse(try await send(request))
    }

    func lookup(isrc: String) async throws -> [PreviewTrack] {
        guard let request = Self.lookupRequest(isrc: isrc) else { return [] }
        return try Self.parse(try await send(request))
    }

    /// Saves the preview as `<uuid>.m4a` in `dir`. The caller inspects the file (`ClipMaker.inspect`).
    func download(_ t: PreviewTrack, into dir: URL) async throws -> URL {
        guard Self.isAllowedHost(t.previewURL) else { throw PreviewError.badHost }
        let data = try await send(Self.fixedHeaders(URLRequest(url: t.previewURL)))
        guard data.count <= Self.maxDownloadBytes else { throw PreviewError.tooLarge }
        guard !data.isEmpty else { throw PreviewError.badResponse }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("\(UUID().uuidString).m4a")
        try data.write(to: file, options: .atomic)
        return file
    }

    /// Folder for 30 s previews awaiting a clip; emptied at launch by the caller.
    static var previewsDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("bellhop-previews", isDirectory: true)
    }

    private func send(_ request: URLRequest) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await fetch(request)
        } catch let e as PreviewError {
            throw e
        } catch is CancellationError {
            throw CancellationError()
        } catch let e as URLError where e.code == .cancelled {
            throw CancellationError()
        } catch {
            throw PreviewError.offline
        }
        guard let http = response as? HTTPURLResponse else { throw PreviewError.badResponse }
        switch http.statusCode {
        case 200..<300: return data
        case 403, 429: throw PreviewError.rateLimited
        default: throw PreviewError.http(http.statusCode)
        }
    }

    // MARK: Live transport (never reached from a test)

    static func live(_ request: URLRequest) async throws -> (Data, URLResponse) {
        try await liveSession.data(for: request)
    }

    private static let liveSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 15
        config.httpAdditionalHeaders = ["User-Agent": userAgent, "Accept-Language": acceptLanguage]
        return URLSession(configuration: config, delegate: RedirectGuard(), delegateQueue: nil)
    }()

    /// A redirect may only lead to another allowed host.
    private final class RedirectGuard: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            guard let url = request.url, MusicPreviewSearch.isAllowedHost(url) else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }
}
