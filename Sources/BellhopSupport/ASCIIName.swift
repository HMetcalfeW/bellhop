/// Byte-level checks for names that end up in URLs, signed text or shell-adjacent places. They work
/// on UTF-8 bytes so that no Unicode normalisation or look-alike can slip through, and they are
/// written by hand because `$` in a regex also matches before a final newline.
public enum ASCIIName {
    public static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
    }

    /// `[A-Za-z0-9_-]`.
    public static func isURLSafe(_ byte: UInt8) -> Bool {
        isAlphanumeric(byte) || byte == 0x5F || byte == 0x2D
    }

    /// `text` is made only of `[A-Za-z0-9_-]` and has a UTF-8 length in `lengths`.
    public static func isURLSafe(_ text: String, lengths: ClosedRange<Int>) -> Bool {
        lengths.contains(text.utf8.count) && text.utf8.allSatisfy(isURLSafe)
    }
}
