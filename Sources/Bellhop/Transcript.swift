import Foundation

/// Bounded reads of a Claude Code transcript (a JSONL file that can reach many MB and is
/// appended to while a session runs). Only a head chunk and a tail chunk are read, never
/// the whole file, and never through mmap (a truncated mapped file crashes the process).
///
/// Sizes were picked from a sample of local transcripts: the first prompt ends within
/// 3 KB, the last ai-title within 20 KB of EOF.
enum Transcript {
    static let headSize = 64 * 1024
    static let tailSize = 256 * 1024

    private static let newline = UInt8(ascii: "\n")
    private static let aiMarker = Data(#""type":"ai-title""#.utf8)
    private static let userMarker = Data(#""type":"user""#.utf8)
    private static let cwdMarker = Data(#""cwd":""#.utf8)
    private static let branchMarker = Data(#""gitBranch":""#.utf8)
    private static let assistantMarker = Data(#""type":"assistant""#.utf8)

    /// The working directory, first real user prompt and recorded branch, from the first `headSize` bytes.
    static func head(_ url: URL) -> (cwd: String, firstPrompt: String?, branch: String?) {
        guard let chunk = read(url, from: .start) else { return ("", nil, nil) }
        var cwd = ""
        var firstPrompt: String?
        var branch: String?
        for line in completeLines(chunk) {
            let wantUser = firstPrompt == nil && line.range(of: userMarker) != nil
            let wantCwd = cwd.isEmpty && line.range(of: cwdMarker) != nil
            let wantBranch = branch == nil && line.range(of: branchMarker) != nil
            guard wantUser || wantCwd || wantBranch, let obj = object(line) else { continue }
            if wantCwd, let c = obj["cwd"] as? String { cwd = c }
            if wantBranch, let b = obj["gitBranch"] as? String, !b.isEmpty { branch = b }
            if wantUser, obj["isMeta"] as? Bool != true, let text = promptText(obj), !text.isEmpty {
                firstPrompt = text
            }
            if !cwd.isEmpty, firstPrompt != nil, branch != nil { break }
        }
        return (cwd, firstPrompt, branch)
    }

    /// The newest non-empty `ai-title`, from the last `tailSize` bytes. Claude rewrites the
    /// title many times a session, so the last one wins.
    static func lastAITitle(_ url: URL) -> String? {
        guard let chunk = read(url, from: .end) else { return nil }
        for line in completeLines(chunk.data, droppingLeading: chunk.cut).reversed() {
            guard line.range(of: aiMarker) != nil,
                  let obj = object(line),
                  let title = obj["aiTitle"] as? String, !title.isEmpty
            else { continue }
            return title
        }
        return nil
    }

    /// The model of the newest assistant message, from the last `tailSize` bytes. Placeholder
    /// ids such as `<synthetic>` are skipped.
    static func lastModel(_ url: URL) -> String? {
        guard let chunk = read(url, from: .end) else { return nil }
        for line in completeLines(chunk.data, droppingLeading: chunk.cut).reversed() {
            guard line.range(of: assistantMarker) != nil,
                  let obj = object(line),
                  let model = (obj["message"] as? [String: Any])?["model"] as? String,
                  !model.isEmpty, !model.hasPrefix("<")
            else { continue }
            return model
        }
        return nil
    }

    /// The last text the main thread's assistant wrote, with the record's `timestamp`, from the
    /// last `tailSize` bytes. A subagent's records (`isSidechain`) are skipped, as are records with
    /// no text block (tool calls) and every non-assistant record, tool output included. Nil when
    /// the tail holds none, as when one long tool output fills it.
    static func lastAssistantText(_ url: URL) -> (text: String, at: Date)? {
        guard let chunk = read(url, from: .end) else { return nil }
        for line in completeLines(chunk.data, droppingLeading: chunk.cut).reversed() {
            guard line.range(of: assistantMarker) != nil,
                  let obj = object(line),
                  obj["type"] as? String == "assistant",
                  obj["isSidechain"] as? Bool != true,
                  let stamp = obj["timestamp"] as? String, let at = date(from: stamp),
                  let text = assistantText(obj)
            else { continue }
            return (text, at)
        }
        return nil
    }

    // MARK: - Chunk reading

    private enum Edge { case start, end }

    private struct Chunk {
        var data: Data
        var cut: Bool   // the chunk starts mid-file, so its first line is partial
    }

    private static func read(_ url: URL, from edge: Edge) -> Chunk? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        guard let size = try? fh.seekToEnd() else { return nil }
        let want = UInt64(edge == .start ? headSize : tailSize)
        let offset = edge == .end && size > want ? size - want : 0
        guard (try? fh.seek(toOffset: offset)) != nil,
              let data = try? fh.read(upToCount: Int(want))
        else { return nil }
        return Chunk(data: data, cut: offset > 0)
    }

    private static func completeLines(_ chunk: Chunk) -> [Data] {
        completeLines(chunk.data, droppingLeading: chunk.cut)
    }

    /// Newline-terminated lines only: a final line without its newline may still be
    /// mid-write (or cut at the chunk edge), and a partial first line is dropped when the
    /// chunk starts mid-file.
    private static func completeLines(_ data: Data, droppingLeading: Bool = false) -> [Data] {
        var lines: [Data] = []
        var start = data.startIndex
        var first = true
        while let nl = data[start...].firstIndex(of: newline) {
            if !(first && droppingLeading) { lines.append(data[start..<nl]) }
            first = false
            start = data.index(after: nl)
        }
        return lines
    }

    private static func object(_ line: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
    }

    /// The last non-empty `text` block of an assistant record.
    private static func assistantText(_ obj: [String: Any]) -> String? {
        guard let msg = obj["message"] as? [String: Any] else { return nil }
        if let s = msg["content"] as? String {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        guard let parts = msg["content"] as? [[String: Any]] else { return nil }
        for part in parts.reversed() where part["type"] as? String == "text" {
            let t = (part["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { return t }
        }
        return nil
    }

    private static func date(from stamp: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: stamp) ?? ISO8601DateFormatter().date(from: stamp)
    }

    private static func promptText(_ obj: [String: Any]) -> String? {
        guard let msg = obj["message"] as? [String: Any] else { return nil }
        var text: String?
        if let s = msg["content"] as? String {
            text = s
        } else if let parts = msg["content"] as? [[String: Any]] {
            text = parts.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: " ")
        }
        guard let t = text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.hasPrefix("<") else { return nil }
        return t
    }
}
