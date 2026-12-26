import Foundation
import WalletDomain

final class PopupMessagePages {
    private static let maximumEncodedPageBytes = 32 * 1_024

    private let reviewToken: UUID
    private let metaID: UUID
    private let ranges: [Range<String.Index>]

    static func page(_ requestedPage: Int, for action: SignMessageAction, reviewToken: UUID,
                     cache: inout PopupMessagePages?) -> (text: String, number: Int, count: Int) {
        let pages: PopupMessagePages
        if let cached = cache, cached.reviewToken == reviewToken, cached.metaID == action.metaID {
            pages = cached
        } else {
            pages = PopupMessagePages(action, reviewToken: reviewToken)
            cache = pages
        }
        let count = pages.ranges.count
        let page = min(max(0, requestedPage), count - 1)
        return (String(action.meta.unicodeScalars[pages.ranges[page]]), page, count)
    }

    private init(_ action: SignMessageAction, reviewToken: UUID) {
        self.reviewToken = reviewToken
        metaID = action.metaID
        let scalars = action.meta.unicodeScalars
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
