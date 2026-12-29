/// For names that end up in URLs, signed text or shell commands. Checks bytes, so no normalisation
/// or look-alike slips through, and uses no regex, whose `$` also matches before a final newline.
public enum ASCIIName {
    public static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
    }

    /// `[A-Za-z0-9_-]`.
    public static func isURLSafe(_ byte: UInt8) -> Bool {
        isAlphanumeric(byte) || byte == 0x5F || byte == 0x2D
    }

    public static func isURLSafe(_ text: String, lengths: ClosedRange<Int>) -> Bool {
        lengths.contains(text.utf8.count) && text.utf8.allSatisfy(isURLSafe)
    }
}
