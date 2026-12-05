import Foundation
@testable import Bellhop

/// iTunes Search API bodies, written from the documented response shape. No network, no resources.
enum PreviewFixtures {
    static let threeSongs = """
    {"resultCount": 3, "results": [
      {"wrapperType":"track","kind":"song","trackId":1001,"artistName":"The Beatles",
       "collectionName":"Abbey Road (Remastered)","trackName":"Come Together",
       "previewUrl":"https://audio-ssl.itunes.apple.com/itunes-assets/a/1.m4a",
       "trackViewUrl":"https://music.apple.com/us/album/come-together/1?i=1001",
       "trackTimeMillis":259946},
      {"wrapperType":"track","kind":"song","trackId":1002,"artistName":"The Beatles",
       "collectionName":"Abbey Road (Remastered)","trackName":"Something",
       "previewUrl":"https://audio-ssl.itunes.apple.com/itunes-assets/a/2.m4a"},
      {"wrapperType":"track","kind":"song","trackId":1003,"artistName":"Beyonc\\u00e9",
       "trackName":"Halo","collectionName":"I Am... Sasha Fierce","trackTimeMillis":261000,
       "previewUrl":"https://audio-ssl.itunes.apple.com/itunes-assets/a/3.m4a"}
    ]}
    """

    static let withoutPreview = """
    {"resultCount": 2, "results": [
      {"wrapperType":"track","kind":"song","trackId":1,"artistName":"A","trackName":"No Preview"},
      {"wrapperType":"track","kind":"song","trackId":2,"artistName":"A","trackName":"Has Preview",
       "previewUrl":"https://audio-ssl.itunes.apple.com/x.m4a"}
    ]}
    """

    static let wrapperAndMissingFields = """
    {"resultCount": 5, "results": [
      {"wrapperType":"artist","artistName":"The Beatles","artistId":136975,
       "previewUrl":"https://audio-ssl.itunes.apple.com/a.m4a"},
      {"wrapperType":"track","kind":"music-video","trackId":9,"artistName":"A","trackName":"Clip",
       "previewUrl":"https://video-ssl.itunes.apple.com/v.m4v"},
      {"wrapperType":"track","kind":"song","artistName":"A","trackName":"No id",
       "previewUrl":"https://audio-ssl.itunes.apple.com/b.m4a"},
      {"wrapperType":"track","kind":"song","trackId":3,"trackName":"No artist",
       "previewUrl":"https://audio-ssl.itunes.apple.com/c.m4a"},
      {"wrapperType":"track","kind":"song","trackId":4,"artistName":"A","trackName":"Kept",
       "previewUrl":"https://audio-ssl.itunes.apple.com/d.m4a"}
    ]}
    """

    static let empty = #"{"resultCount":0,"results":[]}"#
    static let truncated = #"{"resultCount":1,"results":[{"trackId":1,"trackName":"Cut"#
    static let array = #"[{"trackId":1}]"#
    static let noResults = #"{"resultCount":0}"#

    static func data(_ s: String) -> Data { Data(s.utf8) }

    static func track(_ id: Int, _ title: String, _ artist: String, album: String? = nil,
                      ms: Int? = nil, preview: String = "https://audio-ssl.itunes.apple.com/p.m4a") -> PreviewTrack {
        PreviewTrack(id: id, title: title, artist: artist, album: album, durationMs: ms,
                     previewURL: URL(string: preview)!, storeURL: nil)
    }

    static func song(_ title: String, _ artist: String, album: String? = nil, ms: Int? = nil,
                     isrc: String? = nil) -> LibrarySong {
        LibrarySong(id: "s-\(title)", title: title, artist: artist, album: album, durationMs: ms, isrc: isrc)
    }

    static func json(_ tracks: [PreviewTrack]) -> Data {
        let items = tracks.map {
            "{\"wrapperType\":\"track\",\"kind\":\"song\",\"trackId\":\($0.id),\"trackName\":\"\($0.title)\"," +
            "\"artistName\":\"\($0.artist)\",\"previewUrl\":\"\($0.previewURL.absoluteString)\"}"
        }
        return Data("{\"resultCount\":\(items.count),\"results\":[\(items.joined(separator: ","))]}".utf8)
    }
}

/// An injected transport that records every request and answers from a script.
final class FakeFetch: @unchecked Sendable {
    typealias Reply = (URLRequest) throws -> (Data, Int)
    private let lock = NSLock()
    private var log: [URLRequest] = []
    private let reply: Reply

    init(_ reply: @escaping Reply) { self.reply = reply }
    convenience init(status: Int = 200, body: Data = Data()) { self.init { _ in (body, status) } }

    var requests: [URLRequest] { lock.withLock { log } }

    private func record(_ r: URLRequest) { lock.withLock { log.append(r) } }

    var fetch: HTTPFetch {
        { [self] request in
            record(request)
            let (data, status) = try reply(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (data, response)
        }
    }

    var search: MusicPreviewSearch { MusicPreviewSearch(fetch: fetch) }
}
