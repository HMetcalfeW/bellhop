import BellhopSupport
import Testing

struct BackupNamesTests {
    private let file = "settings.json"
    private let stamp = "2026-12-08T101500Z"
    private var prefix: String { "settings.json.bellhop-backup-" }
    private func name(_ suffix: String, base: String = "settings.json") -> String { base + ".bellhop-backup-" + suffix }

    // MARK: the next name

    @Test func anEmptyDirectoryGetsTheUnsuffixedName() {
        #expect(BackupNames.next(existing: [], name: file, stamp: stamp) == name(stamp))
    }

    @Test func aSecondBackupInTheSameSecondGetsSuffixTwo() {
        #expect(BackupNames.next(existing: [name(stamp)], name: file, stamp: stamp) == name(stamp + "-2"))
    }

    @Test func theNextNameIsOnePastTheHighestInThatSecond() {
        let existing = [name(stamp), name(stamp + "-2")]
        #expect(BackupNames.next(existing: existing, name: file, stamp: stamp) == name(stamp + "-3"))
    }

    @Test func aPrunedUnsuffixedNameIsNeverTakenAgain() {
        // Pruning removed the low names; the first free name would be the unsuffixed one, which
        // ranks below `-3` and `-4` although it would be the newest.
        let existing = [name(stamp + "-3"), name(stamp + "-4")]
        #expect(BackupNames.next(existing: existing, name: file, stamp: stamp) == name(stamp + "-5"))
    }

    @Test func aGapBelowTheHighestIsNotFilled() {
        let existing = [name(stamp), name(stamp + "-9")]
        #expect(BackupNames.next(existing: existing, name: file, stamp: stamp) == name(stamp + "-10"))
    }

    @Test func otherSecondsAndOtherFilesAreIgnored() {
        let existing = [
            name("2026-12-08T101499Z-7"), name("2026-12-08T101501Z"),
            name(stamp + "-6", base: "hooks.json"), name(stamp, base: "my-settings.json"),
            "settings.json", "settings.json.bak",
        ]
        #expect(BackupNames.next(existing: existing, name: file, stamp: stamp) == name(stamp))
        #expect(BackupNames.next(existing: existing + [name(stamp)], name: file, stamp: stamp) == name(stamp + "-2"))
    }

    // MARK: stepping past a taken name

    @Test func steppingFromTheUnsuffixedNameGivesSuffixTwo() {
        #expect(BackupNames.following(name(stamp), of: file) == name(stamp + "-2"))
    }

    @Test func steppingCarriesIntoTwoDigits() {
        #expect(BackupNames.following(name(stamp + "-9"), of: file) == name(stamp + "-10"))
        #expect(BackupNames.following(name(stamp + "-10"), of: file) == name(stamp + "-11"))
    }

    @Test func aSteppedNameRanksAboveTheOneItReplaces() {
        let taken = name(stamp + "-4")
        let stepped = try? #require(BackupNames.following(taken, of: file))
        #expect(BackupNames.newestFirst([taken, stepped ?? ""], name: file).first == stepped)
    }

    @Test func steppingFromANameThatIsNotABackupNameGivesNil() {
        #expect(BackupNames.following(name("old"), of: file) == nil)
        #expect(BackupNames.following(name(stamp), of: "hooks.json") == nil)
        #expect(BackupNames.following(file, of: file) == nil)
        #expect(BackupNames.following(name(stamp + "-9223372036854775807"), of: file) == nil)
    }

    // MARK: ranking

    @Test func rankingIsByStampThenSuffixWithTheUnsuffixedNameFirstInItsSecond() {
        let old = name("2026-12-08T101499Z-5")
        let first = name(stamp), second = name(stamp + "-2"), tenth = name(stamp + "-10")
        let later = name("2026-12-08T101501Z")
        #expect(BackupNames.newestFirst([first, old, tenth, later, second], name: file)
            == [later, tenth, second, first, old])
    }

    @Test func rankingLeavesOutWhatIsNotABellhopBackupOfThatFile() {
        let own = name(stamp)
        let others = [
            name(stamp + "-1"), name(stamp + "-0"), name(stamp + "-02"), name(stamp + ".keep"), name("old"), prefix,
            name(stamp, base: "other.json"), "settings.json.backup-" + stamp,
        ]
        #expect(BackupNames.newestFirst(others + [own], name: file) == [own])
    }

    // MARK: parsing

    @Test func parsesTheStampAndTheSuffix() {
        #expect(BackupNames.parse(stamp)?.stamp == stamp && BackupNames.parse(stamp)?.n == 1)
        #expect(BackupNames.parse(stamp + "-2")?.stamp == stamp && BackupNames.parse(stamp + "-2")?.n == 2)
        #expect(BackupNames.parse(stamp + "-120")?.stamp == stamp && BackupNames.parse(stamp + "-120")?.n == 120)
    }

    @Test func aSuffixTheLargestIntCannotSucceedIsNotABackupName() {
        #expect(BackupNames.parse(stamp + "-9223372036854775806")?.stamp == stamp && BackupNames.parse(stamp + "-9223372036854775806")?.n == Int.max - 1)
        #expect(BackupNames.parse(stamp + "-9223372036854775807") == nil)
        #expect(BackupNames.parse(stamp + "-9223372036854775808") == nil)
        #expect(BackupNames.parse(stamp + "-99999999999999999999999") == nil)
    }

    @Test func aPlantedHugeSuffixDoesNotTrapTheNextName() {
        let planted = [name(stamp + "-9223372036854775807"), name(stamp + "-99999999999999999999")]
        #expect(BackupNames.next(existing: planted, name: file, stamp: stamp) == name(stamp))
        #expect(BackupNames.newestFirst(planted, name: file).isEmpty)
        let nearTheEdge = [name(stamp + "-9223372036854775806")]
        #expect(BackupNames.next(existing: nearTheEdge, name: file, stamp: stamp) == name(stamp + "-9223372036854775807"))
    }

    @Test func nonASCIIDigitsAreNotABellhopBackupName() {
        let arabicIndic = "\u{0662}\u{0660}\u{0662}\u{0666}-12-08T101500Z"
        #expect(BackupNames.parse(arabicIndic) == nil)
        #expect(BackupNames.parse(stamp + "-\u{0663}") == nil)
        #expect(BackupNames.parse(stamp + "-1\u{0662}") == nil)
        #expect(BackupNames.parse(stamp + "-\u{FF12}") == nil)
        #expect(BackupNames.newestFirst([name(stamp + "-\u{0663}"), name(arabicIndic)], name: file).isEmpty)
    }
}
