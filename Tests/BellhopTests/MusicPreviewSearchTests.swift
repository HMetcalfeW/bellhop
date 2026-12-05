import Foundation
import Testing
@testable import Bellhop

@Suite struct MusicPreviewRequestTests {
    @Test(arguments: [
        ("the beatles", "the%20beatles"),
        ("AT&T", "AT%26T"),
        ("a+b", "a%2Bb"),
        ("say \"hi\"", "say%20%22hi%22"),
        ("Beyoncé", "Beyonc%C3%A9"),
        ("a=b#c", "a%3Db%23c"),
    ])
    func searchURLIsExact(term: String, encoded: String) throws {
        let r = try #require(MusicPreviewSearch.searchRequest(term: term))
        #expect(r.url?.absoluteString ==
                "https://itunes.apple.com/search?term=\(encoded)&media=music&entity=song&limit=25")
    }

    @Test func searchQueryHasOnlyTheDocumentedItems() throws {
        let r = try #require(MusicPreviewSearch.searchRequest(term: "x", limit: 10))
        let items = URLComponents(url: r.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(items.map(\.name) == ["term", "media", "entity", "limit"])
        #expect(items.last?.value == "10")
        #expect(!r.url!.absoluteString.contains("country"))
    }

    @Test func limitIsClamped() throws {
        #expect(MusicPreviewSearch.searchRequest(term: "x", limit: 0)?.url?.query?.hasSuffix("limit=1") == true)
        #expect(MusicPreviewSearch.searchRequest(term: "x", limit: 999)?.url?.query?.hasSuffix("limit=200") == true)
    }

    @Test func theTermIsTrimmed() throws {
        let r = try #require(MusicPreviewSearch.searchRequest(term: "  abba \n"))
        #expect(r.url?.absoluteString.contains("term=abba&") == true)
    }

    @Test func unusableTermsGiveNil() {
        #expect(MusicPreviewSearch.searchRequest(term: "") == nil)
        #expect(MusicPreviewSearch.searchRequest(term: "  \n ") == nil)
        #expect(MusicPreviewSearch.searchRequest(term: String(repeating: "a", count: 201)) == nil)
        #expect(MusicPreviewSearch.searchRequest(term: String(repeating: "a", count: 200)) != nil)
    }

    @Test func headersAreTheTwoFixedOnes() throws {
        let r = try #require(MusicPreviewSearch.searchRequest(term: "x"))
        #expect(r.httpMethod == "GET")
        #expect(r.allHTTPHeaderFields == ["User-Agent": "Bellhop", "Accept-Language": "en-us"])
        #expect(r.httpBody == nil)
    }

    @Test func lookupURLIsExact() throws {
        let r = try #require(MusicPreviewSearch.lookupRequest(isrc: "USUM71703861"))
        #expect(r.url?.absoluteString == "https://itunes.apple.com/lookup?isrc=USUM71703861&entity=song")
        #expect(r.allHTTPHeaderFields == ["User-Agent": "Bellhop", "Accept-Language": "en-us"])
    }

    @Test func lookupNormalisesAHyphenatedLowercaseCode() throws {
        let r = try #require(MusicPreviewSearch.lookupRequest(isrc: " us-um7-17-03861 "))
        #expect(r.url?.absoluteString == "https://itunes.apple.com/lookup?isrc=USUM71703861&entity=song")
    }

    @Test(arguments: ["", "SHORT", "USUM717038612", "USUM7170386&", "USUM7170386é"])
    func badISRCGivesNil(isrc: String) {
        #expect(MusicPreviewSearch.lookupRequest(isrc: isrc) == nil)
    }
}

@Suite struct MusicPreviewParseTests {
    typealias F = PreviewFixtures

    @Test func parsesThreeSongs() throws {
        let t = try MusicPreviewSearch.parse(F.data(F.threeSongs))
        #expect(t.map(\.id) == [1001, 1002, 1003])
        #expect(t[0] == PreviewTrack(
            id: 1001, title: "Come Together", artist: "The Beatles", album: "Abbey Road (Remastered)",
            durationMs: 259946, previewURL: URL(string: "https://audio-ssl.itunes.apple.com/itunes-assets/a/1.m4a")!,
            storeURL: URL(string: "https://music.apple.com/us/album/come-together/1?i=1001")))
        #expect(t[1].album == "Abbey Road (Remastered)" && t[1].durationMs == nil && t[1].storeURL == nil)
        #expect(t[2].artist == "Beyoncé")
    }

    @Test func skipsAnEntryWithoutPreview() throws {
        let t = try MusicPreviewSearch.parse(F.data(F.withoutPreview))
        #expect(t.map(\.title) == ["Has Preview"])
    }

    @Test func skipsNonSongWrappersAndIncompleteEntries() throws {
        let t = try MusicPreviewSearch.parse(F.data(F.wrapperAndMissingFields))
        #expect(t.map(\.title) == ["Kept"])
    }

    @Test func emptyResultIsAnEmptyList() throws {
        #expect(try MusicPreviewSearch.parse(F.data(F.empty)).isEmpty)
    }

    @Test(arguments: [PreviewFixtures.truncated, PreviewFixtures.array, PreviewFixtures.noResults, "", "null", "not json"])
    func badBodiesAreBadResponse(body: String) {
        #expect(throws: PreviewError.badResponse) { try MusicPreviewSearch.parse(F.data(body)) }
    }
}

@Suite struct MusicPreviewFetchTests {
    typealias F = PreviewFixtures

    @Test func searchReturnsParsedTracksAndSendsOneRequest() async throws {
        let fake = FakeFetch(body: F.data(F.threeSongs))
        let t = try await fake.search.search("the beatles")
        #expect(t.count == 3)
        #expect(fake.requests.count == 1)
        #expect(fake.requests[0].url?.host == "itunes.apple.com")
        #expect(fake.requests[0].allHTTPHeaderFields == ["User-Agent": "Bellhop", "Accept-Language": "en-us"])
    }

    @Test func lookupHitsTheLookupEndpoint() async throws {
        let fake = FakeFetch(body: F.data(F.threeSongs))
        _ = try await fake.search.lookup(isrc: "USUM71703861")
        #expect(fake.requests.map { $0.url?.path } == ["/lookup"])
    }

    @Test func anUnusableTermSendsNothing() async throws {
        let fake = FakeFetch(body: F.data(F.threeSongs))
        #expect(try await fake.search.search("   ").isEmpty)
        #expect(try await fake.search.lookup(isrc: "bad").isEmpty)
        #expect(fake.requests.isEmpty)
    }

    @Test(arguments: [(403, PreviewError.rateLimited), (429, .rateLimited), (500, .http(500)), (404, .http(404)), (302, .http(302))])
    func statusMapsToAnError(status: Int, expected: PreviewError) async {
        let fake = FakeFetch(status: status)
        await #expect(throws: expected) { try await fake.search.search("x") }
    }

    @Test func offlineIsOffline() async {
        let search = MusicPreviewSearch { _ in throw URLError(.notConnectedToInternet) }
        await #expect(throws: PreviewError.offline) { try await search.search("x") }
    }

    @Test func aNonHTTPResponseIsBadResponse() async {
        let search = MusicPreviewSearch { r in (Data(), URLResponse(url: r.url!, mimeType: nil, expectedContentLength: 0, textEncodingName: nil)) }
        await #expect(throws: PreviewError.badResponse) { try await search.search("x") }
    }

    @Test func aBadBodyOn200IsBadResponse() async {
        let fake = FakeFetch(body: F.data(F.truncated))
        await #expect(throws: PreviewError.badResponse) { try await fake.search.search("x") }
    }

    @Test func cancellationIsNotReportedAsOffline() async {
        let search = MusicPreviewSearch { _ in throw URLError(.cancelled) }
        await #expect(throws: CancellationError.self) { try await search.search("x") }
    }
}

@Suite struct MusicPreviewDownloadTests {
    typealias F = PreviewFixtures

    private func tempDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("bellhop-sp3-\(UUID().uuidString)", isDirectory: true)
    }

    @Test func bytesLandUnderAnM4AName() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let payload = Data((0..<2048).map { UInt8($0 % 251) })
        let fake = FakeFetch(body: payload)
        let url = try await fake.search.download(F.track(1, "t", "a"), into: dir)
        #expect(url.pathExtension == "m4a")
        #expect(url.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL)
        #expect(UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil)
        #expect(try Data(contentsOf: url) == payload)
        #expect(fake.requests.count == 1)
        #expect(fake.requests[0].allHTTPHeaderFields == ["User-Agent": "Bellhop", "Accept-Language": "en-us"])
    }

    @Test func twoDownloadsGetDifferentNames() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fake = FakeFetch(body: Data([1, 2, 3]))
        let a = try await fake.search.download(F.track(1, "t", "a"), into: dir)
        let b = try await fake.search.download(F.track(1, "t", "a"), into: dir)
        #expect(a != b)
    }

    @Test(arguments: [
        "http://audio-ssl.itunes.apple.com/p.m4a",
        "https://evil.example.com/p.m4a",
        "https://apple.com.evil.example/p.m4a",
        "https://notapple.com/p.m4a",
        "https://apple.com/p.m4a",
        "file:///etc/hosts",
    ])
    func aBadHostIsRefusedWithNoRequest(url: String) async {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fake = FakeFetch(body: Data([1]))
        await #expect(throws: PreviewError.badHost) {
            try await fake.search.download(F.track(1, "t", "a", preview: url), into: dir)
        }
        #expect(fake.requests.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }

    @Test func anOversizeBodyIsTooLargeAndLeavesNoFile() async {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fake = FakeFetch(body: Data(count: 5 * 1024 * 1024))
        await #expect(throws: PreviewError.tooLarge) { try await fake.search.download(F.track(1, "t", "a"), into: dir) }
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }

    @Test func exactlyTheLimitIsAccepted() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fake = FakeFetch(body: Data(count: MusicPreviewSearch.maxDownloadBytes))
        _ = try await fake.search.download(F.track(1, "t", "a"), into: dir)
    }

    @Test func anEmptyBodyAndAnHTTPErrorSaveNothing() async {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        await #expect(throws: PreviewError.badResponse) {
            try await FakeFetch(body: Data()).search.download(F.track(1, "t", "a"), into: dir)
        }
        await #expect(throws: PreviewError.http(500)) {
            try await FakeFetch(status: 500, body: Data([1])).search.download(F.track(1, "t", "a"), into: dir)
        }
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }

    @Test(arguments: [
        ("https://audio-ssl.itunes.apple.com/a.m4a", true),
        ("https://is1-ssl.mzstatic.com/a.m4a", true),
        ("https://AUDIO.APPLE.COM/a.m4a", true),
        ("https://music.apple.com:443/a", true),
        ("https://music.apple.com:8443/a", false),
        ("https://user@music.apple.com/a", false),
        ("http://music.apple.com/a", false),
        ("https://evilapple.com/a", false),
        ("https://apple.com.evil.example/a", false),
        ("ftp://music.apple.com/a", false),
    ])
    func allowedHosts(url: String, allowed: Bool) {
        #expect(MusicPreviewSearch.isAllowedHost(URL(string: url)!) == allowed)
    }

    @Test func previewsDirectoryIsUnderTheTempDirectory() {
        #expect(MusicPreviewSearch.previewsDirectory.path.hasSuffix("/bellhop-previews"))
    }
}
