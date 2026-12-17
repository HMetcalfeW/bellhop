import Foundation

struct ToneRoot {
    let key: String
    let title: String
    let url: URL
}

struct Tone: Identifiable, Equatable {
    let id: String      // "<root key>/<path below the root without extension>"
    let name: String
    let group: String   // first folder below the root, "" for files directly in it
    let url: URL
}

/// The built-in tones found on this Mac. Paths are never assumed: a root that is missing or
/// empty simply does not appear, and tones are addressed by id so a moved root keeps working.
struct SoundLibrary {
    static let extensions: Set<String> = ["aiff", "aif", "caf", "m4r", "m4a", "wav"]

    /// The alert tones and ringtones sit in a private framework; a macOS update may move them.
    static let systemRoots: [ToneRoot] = {
        let tones = "/System/Library/PrivateFrameworks/ToneLibrary.framework/Versions/A/Resources"
        return [
            ToneRoot(key: "system", title: "Classic", url: URL(fileURLWithPath: "/System/Library/Sounds")),
            ToneRoot(key: "alert", title: "Alert tones", url: URL(fileURLWithPath: "\(tones)/AlertTones")),
            ToneRoot(key: "ring", title: "Ringtones", url: URL(fileURLWithPath: "\(tones)/Ringtones")),
        ]
    }()

    let sections: [(root: ToneRoot, tones: [Tone])]
    private let byID: [String: Tone]

    /// Walks each root recursively, once.
    init(roots: [ToneRoot] = SoundLibrary.systemRoots) {
        var sections: [(root: ToneRoot, tones: [Tone])] = []
        var byID: [String: Tone] = [:]
        for root in roots {
            let tones = Self.tones(in: root)
            guard !tones.isEmpty else { continue }
            sections.append((root, tones))
            for tone in tones { byID[tone.id] = tone }
        }
        self.sections = sections
        self.byID = byID
    }

    func tone(_ id: String) -> Tone? { byID[id] }

    /// "Arpeggio-EncoreInfinitum" -> "Arpeggio", "Night-Owl" -> "Night Owl".
    static func displayName(stem: String) -> String {
        stem.replacingOccurrences(of: "-EncoreInfinitum", with: "")
            .replacingOccurrences(of: "-", with: " ")
    }

    private static func tones(in root: ToneRoot) -> [Tone] {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: root.url.path, isDirectory: &isDir), isDir.boolValue,
              let paths = try? fm.subpathsOfDirectory(atPath: root.url.path)
        else { return [] }

        var seen = Set<String>()
        var tones: [Tone] = []
        for path in paths.sorted() {
            let parts = path.split(separator: "/").map(String.init)
            let file = (path as NSString).lastPathComponent
            guard !parts.contains(where: { $0.hasPrefix(".") }),
                  extensions.contains((file as NSString).pathExtension.lowercased())
            else { continue }
            let url = root.url.appendingPathComponent(path)
            var isFolder: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isFolder), !isFolder.boolValue else { continue }

            let id = "\(root.key)/\((path as NSString).deletingPathExtension)"
            guard seen.insert(id).inserted else { continue }   // a.aiff beside a.caf: first wins
            let stem = (file as NSString).deletingPathExtension
            tones.append(Tone(id: id, name: displayName(stem: stem),
                              group: parts.count > 1 ? parts[0] : "", url: url))
        }
        return tones.sorted { a, b in
            if a.group != b.group { return a.group.caseInsensitiveCompare(b.group) == .orderedAscending }
            let byName = a.name.caseInsensitiveCompare(b.name)
            return byName == .orderedSame ? a.id < b.id : byName == .orderedAscending
        }
    }
}

/// Turns a slot into a file to play. Pure: the file check is injected.
enum SoundResolver {
    private enum Found {
        case silence
        case file(URL)
        case missing
    }

    /// The file a choice names, or nil for silence and for anything that cannot be found.
    /// No fallback here; `resolve` adds it.
    static func url(for c: SoundChoice, settings: SoundSettings, library: SoundLibrary,
                    clipsDir: URL, exists: (URL) -> Bool) -> URL? {
        if case .file(let url) = find(c, settings: settings, library: library, clipsDir: clipsDir, exists: exists) {
            return url
        }
        return nil
    }

    /// True when the slot's own choice points at something that is gone, so the row can say
    /// "Default · chosen sound missing".
    static func isMissing(_ c: SoundChoice, settings: SoundSettings, library: SoundLibrary,
                          clipsDir: URL, exists: (URL) -> Bool) -> Bool {
        if case .missing = find(c, settings: settings, library: library, clipsDir: clipsDir, exists: exists) {
            return true
        }
        return false
    }

    /// What a moment for this bucket plays. A choice that is gone falls back to the slot's
    /// default, then to the first tone there is, then to silence. Never rewrites settings.
    static func resolve(bucket: String, moment: SoundMoment, settings: SoundSettings,
                        library: SoundLibrary, clipsDir: URL, exists: (URL) -> Bool) -> URL? {
        let chosen = settings.choice(bucket: bucket, moment: moment)
        switch find(chosen, settings: settings, library: library, clipsDir: clipsDir, exists: exists) {
        case .silence: return nil
        case .file(let url): return url
        case .missing: break
        }
        let fallback = SoundDefaults.choice(bucket: bucket, moment: moment)
        if case .file(let url) = find(fallback, settings: settings, library: library, clipsDir: clipsDir, exists: exists) {
            return url
        }
        return library.sections.first?.tones.first { exists($0.url) }?.url
    }

    private static func find(_ c: SoundChoice, settings: SoundSettings, library: SoundLibrary,
                             clipsDir: URL, exists: (URL) -> Bool) -> Found {
        switch c {
        case .none:
            return .silence
        case .builtin(let id):
            guard let tone = library.tone(id), exists(tone.url) else { return .missing }
            return .file(tone.url)
        case .clip(let id):
            guard let meta = settings.clips.first(where: { $0.id == id }),
                  Self.isPlainFileName(meta.file)
            else { return .missing }
            let url = clipsDir.appendingPathComponent(meta.file)
            return exists(url) ? .file(url) : .missing
        }
    }

    /// Clip metadata is user-editable JSON; a "file" that climbs out of the Sounds directory
    /// is treated as missing rather than followed.
    private static func isPlainFileName(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("/") && name != "." && name != ".."
    }
}
