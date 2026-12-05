import Foundation

/// Decides whether a catalog result is the same song as a library song. Deliberately strict:
/// a wrong match plays the wrong song, and the clip editor shows what was matched.
enum PreviewMatcher {
    /// Lowercases, folds diacritics, and drops bracketed parts, anything after " - ", "feat."
    /// tails; "&" becomes "and" and punctuation goes.
    static func normalize(_ s: String) -> String {
        let stripped = clean(s, dropBrackets: true)
        return stripped.isEmpty ? clean(s, dropBrackets: false) : stripped
    }

    /// nil: not the same song. Higher is a closer match.
    static func score(_ song: LibrarySong, _ t: PreviewTrack) -> Int? {
        let songTitle = normalize(song.title), trackTitle = normalize(t.title)
        let songArtist = normalize(song.artist), trackArtist = normalize(t.artist)
        guard !songTitle.isEmpty, !trackTitle.isEmpty, !songArtist.isEmpty, !trackArtist.isEmpty else { return nil }
        guard songTitle == trackTitle || songTitle.hasPrefix(trackTitle) || trackTitle.hasPrefix(songTitle) else { return nil }
        guard songArtist == trackArtist || songArtist.contains(trackArtist) || trackArtist.contains(songArtist) else { return nil }

        var score = songTitle == trackTitle ? 4 : 0   // an exact title beats a longer one that merely starts the same
        if songArtist == trackArtist { score += 1 }
        if let a = song.album.map(normalize), let b = t.album.map(normalize), !a.isEmpty, a == b { score += 2 }
        if let a = song.durationMs, let b = t.durationMs {
            let diff = abs(a - b)
            if diff <= 2000 { score += 2 } else if diff <= 5000 { score += 1 }
        }
        return score
    }

    /// The highest score; the earlier result (Apple's own ranking) wins a tie.
    static func best(_ song: LibrarySong, in results: [PreviewTrack]) -> PreviewTrack? {
        var winner: (track: PreviewTrack, score: Int)?
        for t in results {
            guard let s = score(song, t) else { continue }
            if winner == nil || s > winner!.score { winner = (t, s) }
        }
        return winner?.track
    }

    /// ISRC first (undocumented endpoint, so a bad answer falls back), then the name search.
    /// A network failure is thrown: the search would fail the same way.
    static func match(_ song: LibrarySong, using s: MusicPreviewSearch) async throws -> PreviewTrack? {
        if let isrc = song.isrc, !isrc.isEmpty {
            do {
                if let first = try await s.lookup(isrc: isrc).first { return first }
            } catch PreviewError.badResponse {
            } catch PreviewError.http {
            }
        }
        let term = [song.artist, song.title].filter { !$0.isEmpty }.joined(separator: " ")
        return best(song, in: try await s.search(term))
    }

    // MARK: Normalising

    private static func clean(_ s: String, dropBrackets: Bool) -> String {
        var text = s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
        if dropBrackets { text = removingBracketed(text) }
        if let r = text.range(of: " - ") { text = String(text[..<r.lowerBound]) }
        text = text.replacingOccurrences(of: #"\b(feat|ft|featuring)\b.*$"#, with: "",
                                         options: .regularExpression)
        text = text.replacingOccurrences(of: "&", with: " and ")
        text = text.replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "\u{2019}", with: "")
        let mapped = text.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(mapped).split(separator: " ").joined(separator: " ")
    }

    /// Removes `(...)`, `[...]` and `{...}`, nesting included. An unclosed bracket drops the rest.
    private static func removingBracketed(_ s: String) -> String {
        var out = "", depth = 0
        for ch in s {
            if "([{".contains(ch) { depth += 1; out.append(" "); continue }
            if ")]}".contains(ch) { depth = max(0, depth - 1); continue }
            if depth == 0 { out.append(ch) }
        }
        return out
    }
}
