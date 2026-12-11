import BellhopSupport
import Testing

@Suite struct ASCIINameTests {
    @Test func alphanumericBytesAreTheThreeRanges() {
        let accepted = Set(Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz".utf8))
        for byte in UInt8.min...UInt8.max {
            #expect(ASCIIName.isAlphanumeric(byte) == accepted.contains(byte), "byte \(byte)")
        }
    }

    @Test func urlSafeBytesAreAlphanumericsUnderscoreAndHyphen() {
        let accepted = Set(Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_-".utf8))
        for byte in UInt8.min...UInt8.max {
            #expect(ASCIIName.isURLSafe(byte) == accepted.contains(byte), "byte \(byte)")
        }
    }

    @Test(arguments: ["a", "Z9_-", "abc-DEF_123", String(repeating: "x", count: 64)])
    func urlSafeTextWithinTheLengthPasses(text: String) {
        #expect(ASCIIName.isURLSafe(text, lengths: 1...64))
    }

    @Test(arguments: ["", "has space", "dot.dot", "slash/slash", "new\nline", "tab\t", "é", "ａ", "a\u{301}", "../x", "a;b"])
    func textWithAnyOtherCharacterIsRefused(text: String) {
        #expect(!ASCIIName.isURLSafe(text, lengths: 1...64))
    }

    @Test func theLengthIsCountedInBytesAndBoundsAreInclusive() {
        #expect(ASCIIName.isURLSafe("ab", lengths: 2...2))
        #expect(!ASCIIName.isURLSafe("a", lengths: 2...3))
        #expect(!ASCIIName.isURLSafe("abcd", lengths: 2...3))
        #expect(!ASCIIName.isURLSafe("", lengths: 1...3))
        #expect(ASCIIName.isURLSafe("", lengths: 0...3))
    }
}
