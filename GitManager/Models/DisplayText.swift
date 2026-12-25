import Foundation

extension String {
    /// This text for the screen, with invisible characters that can hide or reorder it written out, such as
    /// `<U+202E>`. Never use the result for commands, identity or the clipboard.
    public var displayText: String { writingOutHiddenCharacters(keepingLines: false) }

    func writingOutHiddenCharacters(keepingLines: Bool) -> String {
        func isHidden(_ scalar: Unicode.Scalar) -> Bool {
            switch scalar.value {
            case 0x09: false
            case 0x0A, 0x0D: !keepingLines
            // Control characters, line and paragraph separators, and the characters that turn text around.
            case 0x00...0x1F, 0x7F...0x9F, 0x2028, 0x2029, 0x202A...0x202E, 0x2066...0x2069: true
            // No width at all. The joiners U+200C and U+200D stay: some scripts and emoji need them.
            case 0x200B, 0x2060, 0xFEFF: true
            default: false
            }
        }
        guard unicodeScalars.contains(where: isHidden) else { return self }
        var result = ""
        for scalar in unicodeScalars {
            if isHidden(scalar) {
                let code = String(scalar.value, radix: 16, uppercase: true)
                result += "<U+" + String(repeating: "0", count: max(0, 4 - code.count)) + code + ">"
            } else { result.unicodeScalars.append(scalar) }
        }
        return result
    }

    /// Long messages stall the window. The cause stands in the first or last lines, so both ends stay.
    func keepingBothEnds(bytes limit: Int = 8192) -> String {
        guard utf8.count > 2 * limit else { return self }
        return String(decoding: utf8.prefix(limit), as: UTF8.self) + "\n[Part of this message was left out.]\n"
            + String(decoding: utf8.suffix(limit), as: UTF8.self)
    }
}
