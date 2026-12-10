import Compression
import Foundation

public enum ZipArchiveError: Error, Equatable, LocalizedError {
    case malformed
    case unsupportedMethod(UInt16)

    public var errorDescription: String? {
        switch self {
        case .malformed: "zip 文件已损坏"
        case .unsupportedMethod(let method): "不支持的 zip 压缩方式（\(method)）"
        }
    }
}

/// Read-only access to the stored and deflated entries of a non-Zip64 archive, which is what
/// Zotero writes for WebDAV file sync (`KEY.zip`).
struct ZipArchive {
    struct Entry: Equatable {
        var name: String
        var method: UInt16
        var compressedSize: Int
        var size: Int
        var localHeaderOffset: Int
    }

    let data: Data
    let entries: [Entry]

    init(url: URL) throws {
        try self.init(data: Data(contentsOf: url, options: .mappedIfSafe))
    }

    init(data: Data) throws {
        self.data = data
        self.entries = try Self.readCentralDirectory(data)
    }

    func contents(of entry: Entry) throws -> Data {
        guard try uint32(entry.localHeaderOffset) == 0x0403_4B50 else { throw ZipArchiveError.malformed }
        let nameLength = try Int(uint16(entry.localHeaderOffset + 26))
        let extraLength = try Int(uint16(entry.localHeaderOffset + 28))
        let start = entry.localHeaderOffset + 30 + nameLength + extraLength
        guard start >= 0, start + entry.compressedSize <= data.count else { throw ZipArchiveError.malformed }
        let base = data.startIndex
        let compressed = data[(base + start) ..< (base + start + entry.compressedSize)]
        switch entry.method {
        case 0:
            return Data(compressed)
        case 8:
            return try Self.inflate(compressed, size: entry.size)
        default:
            throw ZipArchiveError.unsupportedMethod(entry.method)
        }
    }

    private static func readCentralDirectory(_ data: Data) throws -> [Entry] {
        let reader = ZipArchive(unchecked: data)
        let floor = max(0, data.count - 22 - 0xFFFF)
        var cursor = data.count - 22
        var end: Int?
        while cursor >= floor {
            if try reader.uint32(cursor) == 0x0605_4B50 { end = cursor; break }
            cursor -= 1
        }
        guard let end else { throw ZipArchiveError.malformed }
        let count = try Int(reader.uint16(end + 10))
        var offset = try Int(reader.uint32(end + 16))
        var entries: [Entry] = []
        entries.reserveCapacity(count)
        for _ in 0 ..< count {
            guard try reader.uint32(offset) == 0x0201_4B50 else { throw ZipArchiveError.malformed }
            let flags = try reader.uint16(offset + 8)
            let nameLength = try Int(reader.uint16(offset + 28))
            let extraLength = try Int(reader.uint16(offset + 30))
            let commentLength = try Int(reader.uint16(offset + 32))
            guard offset + 46 + nameLength <= data.count else { throw ZipArchiveError.malformed }
            let base = data.startIndex
            let nameBytes = data[(base + offset + 46) ..< (base + offset + 46 + nameLength)]
            let name = (flags & 0x0800 != 0 ? String(data: nameBytes, encoding: .utf8) : nil)
                ?? String(data: nameBytes, encoding: .utf8)
                ?? String(decoding: nameBytes, as: UTF8.self)
            try entries.append(Entry(
                name: name,
                method: reader.uint16(offset + 10),
                compressedSize: Int(reader.uint32(offset + 20)),
                size: Int(reader.uint32(offset + 24)),
                localHeaderOffset: Int(reader.uint32(offset + 42))
            ))
            offset += 46 + nameLength + extraLength + commentLength
        }
        return entries
    }

    private init(unchecked data: Data) {
        self.data = data
        self.entries = []
    }

    private static func inflate(_ compressed: Data, size: Int) throws -> Data {
        guard size > 0 else { return Data() }
        var output = Data(count: size)
        let written = output.withUnsafeMutableBytes { destination in
            compressed.withUnsafeBytes { source in
                compression_decode_buffer(
                    destination.bindMemory(to: UInt8.self).baseAddress!, size,
                    source.bindMemory(to: UInt8.self).baseAddress!, compressed.count,
                    nil, COMPRESSION_ZLIB
                )
            }
        }
        guard written == size else { throw ZipArchiveError.malformed }
        return output
    }

    private func uint16(_ offset: Int) throws -> UInt16 {
        guard offset >= 0, offset + 2 <= data.count else { throw ZipArchiveError.malformed }
        let base = data.startIndex + offset
        return UInt16(data[base]) | UInt16(data[base + 1]) << 8
    }

    private func uint32(_ offset: Int) throws -> UInt32 {
        guard offset >= 0, offset + 4 <= data.count else { throw ZipArchiveError.malformed }
        let base = data.startIndex + offset
        return UInt32(data[base]) | UInt32(data[base + 1]) << 8 | UInt32(data[base + 2]) << 16 | UInt32(data[base + 3]) << 24
    }
}
