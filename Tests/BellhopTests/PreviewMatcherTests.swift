import Foundation
import Testing
@testable import Bellhop

@Suite struct PreviewNormalizeTests {
    @Test(arguments: [
        ("Come Together", "come together"),
        ("BEYONCÉ", "beyonce"),
        ("Sigur Rós", "sigur ros"),
        ("Hey Jude (Remastered 2015)", "hey jude"),
        ("Song [Live] {Deluxe}", "song"),
        ("Nested (a (b) c) End", "nested end"),
        ("Come Together - Remastered 2011", "come together"),
        ("Halo feat. Someone", "halo"),
        ("Halo ft. Someone", "halo"),
        ("Halo Featuring Someone Else", "halo"),
        ("Simon & Garfunkel", "simon and garfunkel"),
        ("Rock & Roll", "rock and roll"),
        ("Don't Stop", "dont stop"),
        ("Don\u{2019}t Stop", "dont stop"),
        ("  Hello,   World!!  ", "hello world"),
        ("Soft Cell", "soft cell"),
        ("Self-Control", "self control"),
        ("(Untitled)", "untitled"),
        ("", ""),
    ])
    func normalizes(input: String, expected: String) {
        #expect(PreviewMatcher.normalize(input) == expected)
    }
}

@Suite struct PreviewScoreTests {
    typealias F = PreviewFixtures

    @Test func exactMatchQualifies() {
        #expect(PreviewMatcher.score(F.song("Halo", "Beyoncé"), F.track(1, "Halo", "Beyoncé")) != nil)
    }

    @Test func aRemasterSuffixQualifies() {
        let song = F.song("Come Together", "The Beatles")
        #expect(PreviewMatcher.score(song, F.track(1, "Come Together - Remastered 2009", "The Beatles")) != nil)
        #expect(PreviewMatcher.score(song, F.track(1, "Come Together (Remastered)", "The Beatles")) != nil)
    }

    @Test func aTitlePrefixQualifiesBothWays() {
        #expect(PreviewMatcher.score(F.song("Love", "The Beatles"), F.track(1, "Love Me Do", "The Beatles")) != nil)
        #expect(PreviewMatcher.score(F.song("Love Me Do", "The Beatles"), F.track(1, "Love", "The Beatles")) != nil)
    }

    @Test func aWrongArtistIsRejected() {
        #expect(PreviewMatcher.score(F.song("Halo", "Beyoncé"), F.track(1, "Halo", "Haloo Helsinki!")) == nil)
    }

    @Test func aCoverByAnotherArtistIsRejected() {
        let song = F.song("Hallelujah", "Leonard Cohen")
        #expect(PreviewMatcher.score(song, F.track(1, "Hallelujah", "Jeff Buckley")) == nil)
    }

    @Test func aDifferentTitleIsRejected() {
        #expect(PreviewMatcher.score(F.song("Halo", "Beyoncé"), F.track(1, "Crazy in Love", "Beyoncé")) == nil)
        // a substring that is not a prefix does not count
        #expect(PreviewMatcher.score(F.song("Love", "X"), F.track(1, "Endless Love", "X")) == nil)
    }

    @Test func artistContainmentQualifies() {
        let song = F.song("Under Pressure", "Queen")
        #expect(PreviewMatcher.score(song, F.track(1, "Under Pressure", "Queen & David Bowie")) != nil)
        #expect(PreviewMatcher.score(F.song("Under Pressure", "Queen & David Bowie"), F.track(1, "Under Pressure", "Queen")) != nil)
    }

    @Test func emptyFieldsNeverQualify() {
        #expect(PreviewMatcher.score(F.song("", "A"), F.track(1, "", "A")) == nil)
        #expect(PreviewMatcher.score(F.song("T", ""), F.track(1, "T", "")) == nil)
    }

    @Test func albumAndDurationAddToTheScore() throws {
        let base = try #require(PreviewMatcher.score(F.song("T", "A"), F.track(1, "T", "A")))
        let album = try #require(PreviewMatcher.score(F.song("T", "A", album: "Abbey Road (Remastered)"),
                                                      F.track(1, "T", "A", album: "Abbey Road")))
        let close = try #require(PreviewMatcher.score(F.song("T", "A", ms: 200_000), F.track(1, "T", "A", ms: 201_900)))
        let near = try #require(PreviewMatcher.score(F.song("T", "A", ms: 200_000), F.track(1, "T", "A", ms: 204_900)))
        let far = try #require(PreviewMatcher.score(F.song("T", "A", ms: 200_000), F.track(1, "T", "A", ms: 205_100)))
        #expect(album == base + 2)
        #expect(close == base + 2)
        #expect(near == base + 1)
        #expect(far == base)
    }

    @Test func aDifferentAlbumDoesNotDisqualify() {
        #expect(PreviewMatcher.score(F.song("T", "A", album: "One"), F.track(1, "T", "A", album: "Two")) != nil)
    }
}

@Suite struct PreviewBestTests {
    typealias F = PreviewFixtures

    @Test func noCandidateIsNil() {
        let song = F.song("Halo", "Beyoncé")
        #expect(PreviewMatcher.best(song, in: []) == nil)
        #expect(PreviewMatcher.best(song, in: [F.track(1, "Halo", "Someone Else")]) == nil)
    }

    @Test func theFirstOfAnEqualPairWins() {
        let song = F.song("Halo", "Beyoncé")
        let a = F.track(1, "Halo", "Beyoncé"), b = F.track(2, "Halo", "Beyoncé")
        #expect(PreviewMatcher.best(song, in: [a, b]) == a)
    }

    @Test func albumBreaksATie() {
        let song = F.song("Halo", "Beyoncé", album: "I Am... Sasha Fierce")
        let wrong = F.track(1, "Halo", "Beyoncé", album: "Greatest Hits")
        let right = F.track(2, "Halo", "Beyoncé", album: "I Am... Sasha Fierce")
        #expect(PreviewMatcher.best(song, in: [wrong, right]) == right)
    }

    @Test func durationBreaksATie() {
        let song = F.song("Halo", "Beyoncé", ms: 261_000)
        let live = F.track(1, "Halo", "Beyoncé", ms: 330_000)
        let studio = F.track(2, "Halo", "Beyoncé", ms: 261_500)
        #expect(PreviewMatcher.best(song, in: [live, studio]) == studio)
    }

    @Test func anExactTitleBeatsALongerOneThatStartsTheSame() {
        let song = F.song("Love", "The Beatles")
        let longer = F.track(1, "Love Me Do", "The Beatles"), exact = F.track(2, "Love", "The Beatles")
        #expect(PreviewMatcher.best(song, in: [longer, exact]) == exact)
    }

    @Test func aCoverIsSkippedForALaterRealMatch() {
        let song = F.song("Hallelujah", "Leonard Cohen")
        let cover = F.track(1, "Hallelujah", "Jeff Buckley"), real = F.track(2, "Hallelujah", "Leonard Cohen")
        #expect(PreviewMatcher.best(song, in: [cover, real]) == real)
    }
}

@Suite struct PreviewMatchTests {
    typealias F = PreviewFixtures

    private func term(_ r: URLRequest) -> String? {
        URLComponents(url: r.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "term" }?.value
    }

    @Test func anISRCLookupWinsAndSkipsTheSearch() async throws {
        let hit = F.track(7, "Whatever", "Anyone")
        let fake = FakeFetch(body: F.json([hit, F.track(8, "Other", "Other")]))
        let found = try await PreviewMatcher.match(F.song("Halo", "Beyoncé", isrc: "USSM10803620"), using: fake.search)
        #expect(found?.id == 7)
        #expect(fake.requests.map { $0.url?.path } == ["/lookup"])
    }

    @Test func anEmptyLookupFallsBackToTheSearch() async throws {
        let fake = FakeFetch { r in
            r.url?.path == "/lookup" ? (F.data(F.empty), 200) : (F.json([F.track(5, "Halo", "Beyoncé")]), 200)
        }
        let found = try await PreviewMatcher.match(F.song("Halo", "Beyoncé", isrc: "USSM10803620"), using: fake.search)
        #expect(found?.id == 5)
        #expect(fake.requests.map { $0.url?.path } == ["/lookup", "/search"])
    }

    @Test func aBrokenLookupFallsBackToTheSearch() async throws {
        let fake = FakeFetch { r in
            r.url?.path == "/lookup" ? (Data("<html>".utf8), 200) : (F.json([F.track(5, "Halo", "Beyoncé")]), 200)
        }
        let found = try await PreviewMatcher.match(F.song("Halo", "Beyoncé", isrc: "USSM10803620"), using: fake.search)
        #expect(found?.id == 5)
    }

    @Test func aSongWithoutAnISRCSearchesForArtistThenTitle() async throws {
        let fake = FakeFetch(body: F.json([F.track(5, "Halo", "Beyoncé")]))
        let found = try await PreviewMatcher.match(F.song("Halo", "Beyoncé"), using: fake.search)
        #expect(found?.id == 5)
        #expect(fake.requests.count == 1)
        #expect(fake.requests.first.flatMap(term) == "Beyoncé Halo")
        #expect(fake.requests.first?.url?.path == "/search")
    }

    @Test func nothingQualifyingIsNil() async throws {
        let fake = FakeFetch(body: F.json([F.track(1, "Halo", "Haloo Helsinki!"), F.track(2, "Crazy", "Beyoncé")]))
        #expect(try await PreviewMatcher.match(F.song("Halo", "Beyoncé"), using: fake.search) == nil)
    }

    @Test func aNetworkFailureIsThrown() async {
        let offline = MusicPreviewSearch { _ in throw URLError(.notConnectedToInternet) }
        await #expect(throws: PreviewError.offline) {
            try await PreviewMatcher.match(F.song("Halo", "Beyoncé", isrc: "USSM10803620"), using: offline)
        }
        let limited = FakeFetch(status: 429)
        await #expect(throws: PreviewError.rateLimited) {
            try await PreviewMatcher.match(F.song("Halo", "Beyoncé"), using: limited.search)
        }
    }

    @Test func anOverlongTermSendsNothing() async throws {
        let fake = FakeFetch(body: F.json([F.track(1, "x", "y")]))
        let song = F.song(String(repeating: "t", count: 150), String(repeating: "a", count: 100))
        #expect(try await PreviewMatcher.match(song, using: fake.search) == nil)
        #expect(fake.requests.isEmpty)
    }
}
