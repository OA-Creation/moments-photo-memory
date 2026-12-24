// high-risk: privacy: takes everything but the picture out of a JPEG before it is sent
import Foundation

/// A small JPEG that carries nothing but its picture. The system's encoder
/// writes blocks of its own (Exif, a colour profile), so what goes out is
/// cleaned here and not trusted to be clean.
public struct DrawnFilmPicture: Equatable, Sendable {
    public let jpeg: Data

    /// Nil when `data` is not a whole JPEG, or is larger than may be sent.
    public init?(cleaning data: Data) {
        let bytes = [UInt8](data)
        guard bytes.count > 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return nil }
        var clean: [UInt8] = [0xFF, 0xD8]
        var position = 2
        var sized = false
        while position + 4 <= bytes.count {
            guard bytes[position] == 0xFF else { return nil }
            let marker = bytes[position + 1]
            if marker == 0xFF { position += 1; continue }
            let length = Int(bytes[position + 2]) << 8 | Int(bytes[position + 3])
            let end = position + 2 + length
            guard length >= 2, end <= bytes.count else { return nil }
            switch marker {
            case 0xC0...0xC2:
                guard length >= 8 else { return nil }
                let height = Int(bytes[position + 5]) << 8 | Int(bytes[position + 6])
                let width = Int(bytes[position + 7]) << 8 | Int(bytes[position + 8])
                guard width > 0, height > 0, max(width, height) <= DrawnFilmPacket.maximumPixels else { return nil }
                sized = true
                clean += bytes[position..<end]
            case 0xC4, 0xDB, 0xDD:
                clean += bytes[position..<end]
            case 0xDA:
                // The picture itself, up to its end marker; anything after
                // that (a second picture, a video) is dropped.
                guard sized, let close = Self.end(of: bytes, from: end) else { return nil }
                clean += bytes[position..<close]
                jpeg = Data(clean)
                return
            case 0xE0...0xEF, 0xFE:
                break
            default:
                return nil
            }
            position = end
        }
        return nil
    }

    /// Just past the end marker of the scan data that starts at `start`.
    /// A progressive picture has tables and further scans in between; a
    /// comment or app block there makes the picture unusable.
    private static func end(of bytes: [UInt8], from start: Int) -> Int? {
        var position = start
        while position + 1 < bytes.count {
            guard bytes[position] == 0xFF else { position += 1; continue }
            switch bytes[position + 1] {
            case 0x00, 0xD0...0xD7: position += 2
            case 0xFF: position += 1
            case 0xD9: return position + 2
            case 0xC4, 0xDA, 0xDB, 0xDD:
                guard position + 3 < bytes.count else { return nil }
                position += 2 + (Int(bytes[position + 2]) << 8 | Int(bytes[position + 3]))
            default: return nil
            }
        }
        return nil
    }
}
