import Foundation

/// A plain zip archive, as the film studio reads (`unzip`, Python's
/// `zipfile`). Entries are stored, not compressed: a chapter package is
/// almost all JPEG, which does not shrink. Names are UTF-8.
public struct FilmZipWriter {
    private var body = Data()
    private var central = Data()
    private var count = 0
    private var names: Set<String> = []

    public init() {}

    public enum Problem: Error, Equatable {
        case badName(String)
        case duplicate(String)
        /// Over 4 GB or 65,535 entries: never a chapter package.
        case tooLarge
    }

    public mutating func add(_ name: String, _ data: Data) throws {
        guard !name.isEmpty, !name.hasPrefix("/"), !name.contains("\\"), !name.split(separator: "/").contains("..") else { throw Problem.badName(name) }
        guard names.insert(name).inserted else { throw Problem.duplicate(name) }
        let nameData = Data(name.utf8)
        guard body.count + data.count + 30 + nameData.count < Int(UInt32.max), count < 65_535 else { throw Problem.tooLarge }
        let crc = Self.crc32(data)
        let offset = UInt32(body.count)
        let size = UInt32(data.count)

        var local = Data()
        local.append32(0x04034b50)
        local.append16(20)          // version needed
        local.append16(0x0800)      // UTF-8 names
        local.append16(0)           // stored
        local.append16(0); local.append16(0x21) // 00:00, 1980-01-01
        local.append32(crc); local.append32(size); local.append32(size)
        local.append16(UInt16(nameData.count)); local.append16(0)
        body.append(local); body.append(nameData); body.append(data)

        central.append32(0x02014b50)
        central.append16(0x031e)    // made by Unix, 3.0
        central.append16(20); central.append16(0x0800); central.append16(0)
        central.append16(0); central.append16(0x21)
        central.append32(crc); central.append32(size); central.append32(size)
        central.append16(UInt16(nameData.count)); central.append16(0); central.append16(0)
        central.append16(0); central.append16(0)
        central.append32(0o100644 << 16) // regular file, rw-r--r--
        central.append32(offset)
        central.append(nameData)
        count += 1
    }

    public func finished() throws -> Data {
        guard body.count + central.count < Int(UInt32.max) else { throw Problem.tooLarge }
        var out = body
        out.append(central)
        out.append32(0x06054b50)
        out.append16(0); out.append16(0)
        out.append16(UInt16(count)); out.append16(UInt16(count))
        out.append32(UInt32(central.count)); out.append32(UInt32(body.count))
        out.append16(0)
        return out
    }

    private static let table: [UInt32] = (0..<256).map { n -> UInt32 in
        var c = UInt32(n)
        for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
        return c
    }

    public static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for byte in bytes { crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        }
        return crc ^ 0xFFFF_FFFF
    }
}

/// Reads a stored-or-deflated zip's directory and its stored entries: enough
/// for the files a film run hands back inside `source.zip`-like archives and
/// for the tests to read a package back. Deflated entries are listed but
/// not inflated.
public struct FilmZipReader {
    public struct Entry: Equatable {
        public var name: String
        public var stored: Bool
        public var size: Int
        fileprivate var offset: Int
        fileprivate var compressedSize: Int
    }

    public let data: Data
    public let entries: [Entry]

    public init?(_ data: Data) {
        self.data = data
        let bytes = [UInt8](data)
        guard bytes.count >= 22 else { return nil }
        var end = -1
        var i = bytes.count - 22
        while i >= max(0, bytes.count - 65_557) {
            if bytes.u32(i) == 0x06054b50 { end = i; break }
            i -= 1
        }
        guard end >= 0 else { return nil }
        let total = Int(bytes.u16(end + 10))
        var cursor = Int(bytes.u32(end + 16))
        var entries: [Entry] = []
        for _ in 0..<total {
            guard cursor + 46 <= bytes.count, bytes.u32(cursor) == 0x02014b50 else { return nil }
            let method = bytes.u16(cursor + 10)
            let compressed = Int(bytes.u32(cursor + 20)), size = Int(bytes.u32(cursor + 24))
            let nameLength = Int(bytes.u16(cursor + 28)), extra = Int(bytes.u16(cursor + 30)), comment = Int(bytes.u16(cursor + 32))
            let offset = Int(bytes.u32(cursor + 42))
            guard cursor + 46 + nameLength <= bytes.count,
                  let name = String(bytes: bytes[(cursor + 46)..<(cursor + 46 + nameLength)], encoding: .utf8) else { return nil }
            entries.append(Entry(name: name, stored: method == 0, size: size, offset: offset, compressedSize: compressed))
            cursor += 46 + nameLength + extra + comment
        }
        self.entries = entries
    }

    public func contents(of name: String) -> Data? {
        guard let entry = entries.first(where: { $0.name == name }), entry.stored else { return nil }
        let bytes = data
        let start = data.startIndex + entry.offset
        guard entry.offset + 30 <= bytes.count else { return nil }
        let header = [UInt8](bytes[start..<(start + 30)])
        guard header.u32(0) == 0x04034b50 else { return nil }
        let dataStart = start + 30 + Int(header.u16(26)) + Int(header.u16(28))
        guard dataStart + entry.compressedSize <= bytes.endIndex else { return nil }
        return Data(bytes[dataStart..<(dataStart + entry.compressedSize)])
    }
}

private extension Data {
    mutating func append16(_ value: UInt16) { append(UInt8(value & 0xFF)); append(UInt8(value >> 8)) }
    mutating func append32(_ value: UInt32) { for shift in [0, 8, 16, 24] { append(UInt8(truncatingIfNeeded: value >> UInt32(shift))) } }
}

private extension Array where Element == UInt8 {
    func u16(_ i: Int) -> UInt16 { UInt16(self[i]) | UInt16(self[i + 1]) << 8 }
    func u32(_ i: Int) -> UInt32 { UInt32(self[i]) | UInt32(self[i + 1]) << 8 | UInt32(self[i + 2]) << 16 | UInt32(self[i + 3]) << 24 }
}
