import Foundation

public enum ApprovalTextSanitizer {
    private static let unsafeFormatScalars = CharacterSet(charactersIn: "\u{061c}\u{200b}\u{200c}\u{200d}\u{200e}\u{200f}\u{202a}\u{202b}\u{202c}\u{202d}\u{202e}\u{2060}\u{2066}\u{2067}\u{2068}\u{2069}\u{feff}")

    public static func networkLabel(_ network: EthereumNetwork) -> String {
        let name = inline(network.name)
        return name.isEmpty ? network.chainIdHexString : "\(network.chainIdHexString) · \(name)"
    }

    public static func currencySymbol(_ text: String) -> String {
        let scalars = text.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0)
        }
        return inline(String(String.UnicodeScalarView(scalars)), maxLength: 64)
    }

    public static func inline(_ text: String, maxLength: Int = 500) -> String {
        guard maxLength > 0 else { return "" }

        var result = ""
        result.reserveCapacity(min(maxLength, 500))
        var scalarCount = 0

        func truncated(_ value: String) -> String {
            guard maxLength > 3 else { return String(repeating: ".", count: maxLength) }
            return String(String.UnicodeScalarView(value.unicodeScalars.prefix(maxLength - 3))) + "..."
        }

        func append(_ value: String) -> String? {
            let count = value.unicodeScalars.count
            guard count <= maxLength - scalarCount else {
                return truncated(result + value)
            }
            result += value
            scalarCount += count
            return nil
        }

        for scalar in text.unicodeScalars {
            let replacement: String
            switch scalar {
            case "\n":
                replacement = "\\n"
            case "\r":
                replacement = "\\r"
            case "\t":
                replacement = "\\t"
            case _ where CharacterSet.newlines.contains(scalar):
                replacement = "\\n"
            case _ where unsafeFormatScalars.contains(scalar):
                continue
            case _ where CharacterSet.controlCharacters.contains(scalar):
                replacement = " "
            default:
                replacement = String(scalar)
            }

            if let truncated = append(replacement) {
                return truncated
            }
        }

        return result
    }
}

