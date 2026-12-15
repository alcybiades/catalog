import Compression
import Foundation

/// A read-only zip archive in memory (Office Open XML files are zips):
/// the central directory, Zip64 sizes and offsets, stored and deflated
/// entries (inflated with the Compression framework). Plus a small writer
/// for fixtures and tests.
public struct ZipArchive: Sendable {
    public struct Entry: Equatable, Sendable {
        public var name: String
        public var method: UInt16
        public var compressedSize: Int
        public var uncompressedSize: Int
        public var crc32: UInt32
        var localHeaderOffset: Int
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case notAZip
        case damaged(String)
        case missing(String)
        case unsupportedMethod(UInt16)
        case tooLarge(String)

        public var description: String {
            switch self {
            case .notAZip: "The file isn’t a zip archive."
            case .damaged(let why): "The archive is damaged (\(why))."
            case .missing(let name): "The archive has no “\(name)”."
            case .unsupportedMethod(let method): "The archive uses compression method \(method), which can’t be read."
            case .tooLarge(let name): "“\(name)” is too large to open."
            }
        }
    }

    public let entries: [Entry]
    private let data: Data
    private let byName: [String: Int]

    /// Entries larger than this when inflated are refused.
    public static let maximumEntrySize = 1 << 30

    public init(data: Data) throws {
        self.data = data
        let count = data.count
        guard count >= 22 else { throw Failure.notAZip }
        // The end of central directory record, searched for from the end
        // (it may be followed by a comment of up to 64 KB).
        var eocd = -1
        var position = count - 22
        let lowest = max(0, count - 22 - 65_535)
        while position >= lowest {
            if data.u32(position) == 0x0605_4B50 { eocd = position; break }
            position -= 1
        }
        guard eocd >= 0 else { throw Failure.notAZip }
        var entryCount = Int(data.u16(eocd + 10))
        var directorySize = Int(data.u32(eocd + 12))
        var directoryOffset = Int(data.u32(eocd + 16))
        // Zip64: a locator just before the record points at a bigger one.
        if eocd >= 20, data.u32(eocd - 20) == 0x0706_4B50 {
            let record = Int(data.u64(eocd - 20 + 8))
            if record >= 0, record + 56 <= count, data.u32(record) == 0x0606_4B50 {
                entryCount = Int(data.u64(record + 32))
                directorySize = Int(data.u64(record + 40))
                directoryOffset = Int(data.u64(record + 48))
            }
        }
        guard directoryOffset >= 0, directorySize >= 0, directoryOffset + directorySize <= count else {
            throw Failure.damaged("the directory is out of range")
        }
        var entries: [Entry] = []
        entries.reserveCapacity(min(entryCount, 100_000))
        var cursor = directoryOffset
        for _ in 0..<entryCount {
            guard cursor + 46 <= count, data.u32(cursor) == 0x0201_4B50 else { throw Failure.damaged("a directory entry is malformed") }
            let method = data.u16(cursor + 10)
            let crc = data.u32(cursor + 16)
            var compressed = Int(data.u32(cursor + 20))
            var uncompressed = Int(data.u32(cursor + 24))
            let nameLength = Int(data.u16(cursor + 28))
            let extraLength = Int(data.u16(cursor + 30))
            let commentLength = Int(data.u16(cursor + 32))
            var offset = Int(data.u32(cursor + 42))
            let nameStart = cursor + 46
            guard nameStart + nameLength + extraLength <= count else { throw Failure.damaged("a name runs past the end") }
            let name = String(decoding: data[(data.startIndex + nameStart)..<(data.startIndex + nameStart + nameLength)], as: UTF8.self)
            // Zip64 extra field: the values that overflowed, in order.
            var extra = nameStart + nameLength
            let extraEnd = extra + extraLength
            while extra + 4 <= extraEnd {
                let id = data.u16(extra), size = Int(data.u16(extra + 2))
                if id == 0x0001 {
                    var field = extra + 4
                    if uncompressed == 0xFFFF_FFFF, field + 8 <= extraEnd { uncompressed = Int(data.u64(field)); field += 8 }
                    if compressed == 0xFFFF_FFFF, field + 8 <= extraEnd { compressed = Int(data.u64(field)); field += 8 }
                    if offset == 0xFFFF_FFFF, field + 8 <= extraEnd { offset = Int(data.u64(field)); field += 8 }
                }
                extra += 4 + size
            }
            entries.append(Entry(name: name, method: method, compressedSize: compressed, uncompressedSize: uncompressed,
                                 crc32: crc, localHeaderOffset: offset))
            cursor = nameStart + nameLength + extraLength + commentLength
        }
        self.entries = entries
        var byName: [String: Int] = [:]
        for (index, entry) in entries.enumerated() where byName[entry.name] == nil { byName[entry.name] = index }
        self.byName = byName
    }

    public init(url: URL) throws {
        try self.init(data: Data(contentsOf: url, options: .mappedIfSafe))
    }

    public func contains(_ name: String) -> Bool { byName[name] != nil }

    /// An entry's bytes, inflated.
    public func data(for name: String) throws -> Data {
        guard let index = byName[name] else { throw Failure.missing(name) }
        let entry = entries[index]
        let header = entry.localHeaderOffset
        guard header >= 0, header + 30 <= data.count, data.u32(header) == 0x0403_4B50 else {
            throw Failure.damaged("“\(name)” has no local header")
        }
        let start = header + 30 + Int(data.u16(header + 26)) + Int(data.u16(header + 28))
        guard start + entry.compressedSize <= data.count else { throw Failure.damaged("“\(name)” runs past the end") }
        guard entry.uncompressedSize <= Self.maximumEntrySize else { throw Failure.tooLarge(name) }
        let compressed = data[(data.startIndex + start)..<(data.startIndex + start + entry.compressedSize)]
        switch entry.method {
        case 0:
            return Data(compressed)
        case 8:
            if entry.uncompressedSize == 0 { return Data() }
            guard entry.compressedSize > 0 else { throw Failure.damaged("“\(name)” is empty") }
            var output = Data(count: entry.uncompressedSize)
            let written = output.withUnsafeMutableBytes { destination in
                compressed.withUnsafeBytes { source in
                    compression_decode_buffer(destination.bindMemory(to: UInt8.self).baseAddress!, entry.uncompressedSize,
                                              source.bindMemory(to: UInt8.self).baseAddress!, entry.compressedSize, nil, COMPRESSION_ZLIB)
                }
            }
            guard written == entry.uncompressedSize else { throw Failure.damaged("“\(name)” doesn’t inflate") }
            return output
        default:
            throw Failure.unsupportedMethod(entry.method)
        }
    }

    // MARK: Writing

    /// A zip of `files` (name, bytes), deflated when `compress` is set and
    /// it helps. Small archives only (no Zip64).
    public static func archive(_ files: [(name: String, data: Data)], compress: Bool = true) -> Data {
        var output = Data()
        var directory = Data()
        for file in files {
            let crc = crc32(file.data)
            var method: UInt16 = 0
            var payload = file.data
            if compress, !file.data.isEmpty, let deflated = deflate(file.data), deflated.count < file.data.count {
                method = 8
                payload = deflated
            }
            let name = Data(file.name.utf8)
            let offset = output.count
            output.appendLE(UInt32(0x0403_4B50))
            output.appendLE(UInt16(20)); output.appendLE(UInt16(0x0800)); output.appendLE(method)
            output.appendLE(UInt16(0)); output.appendLE(UInt16(0x21)) // time, date (1980-01-01)
            output.appendLE(crc); output.appendLE(UInt32(payload.count)); output.appendLE(UInt32(file.data.count))
            output.appendLE(UInt16(name.count)); output.appendLE(UInt16(0))
            output.append(name)
            output.append(payload)

            directory.appendLE(UInt32(0x0201_4B50))
            directory.appendLE(UInt16(20)); directory.appendLE(UInt16(20)); directory.appendLE(UInt16(0x0800)); directory.appendLE(method)
            directory.appendLE(UInt16(0)); directory.appendLE(UInt16(0x21))
            directory.appendLE(crc); directory.appendLE(UInt32(payload.count)); directory.appendLE(UInt32(file.data.count))
            directory.appendLE(UInt16(name.count)); directory.appendLE(UInt16(0)); directory.appendLE(UInt16(0))
            directory.appendLE(UInt16(0)); directory.appendLE(UInt16(0)); directory.appendLE(UInt32(0))
            directory.appendLE(UInt32(offset))
            directory.append(name)
        }
        let directoryOffset = output.count
        output.append(directory)
        output.appendLE(UInt32(0x0605_4B50))
        output.appendLE(UInt16(0)); output.appendLE(UInt16(0))
        output.appendLE(UInt16(files.count)); output.appendLE(UInt16(files.count))
        output.appendLE(UInt32(directory.count)); output.appendLE(UInt32(directoryOffset))
        output.appendLE(UInt16(0))
        return output
    }

    /// Raw DEFLATE (what zip's method 8 holds).
    static func deflate(_ data: Data) -> Data? {
        let capacity = data.count + data.count / 10 + 1024
        var output = Data(count: capacity)
        let written = output.withUnsafeMutableBytes { destination in
            data.withUnsafeBytes { source in
                compression_encode_buffer(destination.bindMemory(to: UInt8.self).baseAddress!, capacity,
                                          source.bindMemory(to: UInt8.self).baseAddress!, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else { return nil }
        output.count = written
        return output
    }

    private static let crcTable: [UInt32] = (0..<256).map { index in
        var value = UInt32(index)
        for _ in 0..<8 { value = value & 1 == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1 }
        return value
    }

    public static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data { crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        return crc ^ 0xFFFF_FFFF
    }
}

private extension Data {
    func u16(_ offset: Int) -> UInt16 {
        withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt16.self) }.littleEndian
    }
    func u32(_ offset: Int) -> UInt32 {
        withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }.littleEndian
    }
    func u64(_ offset: Int) -> UInt64 {
        withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self) }.littleEndian
    }
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
