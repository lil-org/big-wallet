import Foundation

struct PopupMessagePages {
    private static let maximumEncodedPageBytes = 32 * 1_024

    let text: String
    private let ranges: [Range<String.Index>]

    var count: Int { ranges.count }

    subscript(page: Int) -> String {
        String(text.unicodeScalars[ranges[page]])
    }

    init(_ text: String) {
        self.text = text
        let scalars = text.unicodeScalars
        var ranges = [Range<String.Index>]()
        var start = scalars.startIndex
        var cursor = start
        var lineEnd: String.Index?
        var bytes = 0
        while cursor < scalars.endIndex {
            let scalar = scalars[cursor]
            let encodedBytes = Self.encodedByteUpperBound(scalar)
            if bytes + encodedBytes > Self.maximumEncodedPageBytes {
                let end = lineEnd ?? cursor
                ranges.append(start..<end)
                start = end
                cursor = end
                lineEnd = nil
                bytes = 0
                continue
            }
            bytes += encodedBytes
            cursor = scalars.index(after: cursor)
            if scalar == "\n" { lineEnd = cursor }
        }
        if start < scalars.endIndex || ranges.isEmpty {
            ranges.append(start..<scalars.endIndex)
        }
        self.ranges = ranges
    }

    private static func encodedByteUpperBound(_ scalar: Unicode.Scalar) -> Int {
        switch scalar.value {
        case 0...0x1f: 6
        case 0x22, 0x2f, 0x5c: 2
        case 0x20...0x7e: 1
        case 0x7f...0xffff: 6
        default: 12
        }
    }
}
