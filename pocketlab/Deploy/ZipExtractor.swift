import Compression
import Foundation

/// Small, dependency-free ZIP reader supporting `stored` and `deflate` entries.
///
/// Security rules:
/// - Rejects absolute paths, `..`, backslashes and NUL bytes (zip-slip).
/// - Rejects symlinks, encrypted entries and ZIP64 archives.
/// - Enforces limits on entry count, total uncompressed size and compression ratio (zip bombs).
/// - Verifies CRC-32 of every extracted file.
nonisolated struct ZipExtractor {
    struct Limits: Sendable {
        var maxEntries = 5_000
        var maxTotalUncompressedBytes: UInt64 = 200 * 1024 * 1024
        /// Highly repetitive text can legitimately compress ~1000:1; the total size cap is the main bomb guard.
        var maxCompressionRatio: UInt64 = 2_000
    }

    enum ZipError: Error, Equatable, CustomStringConvertible {
        case notAZip
        case unsupported(String)
        case corrupt(String)
        case unsafePath(String)
        case limitExceeded(String)

        var description: String {
            switch self {
            case .notAZip: return "Not a ZIP archive"
            case .unsupported(let s): return "Unsupported ZIP feature: \(s)"
            case .corrupt(let s): return "Corrupt ZIP: \(s)"
            case .unsafePath(let s): return "Unsafe path in ZIP: \(s)"
            case .limitExceeded(let s): return "ZIP limit exceeded: \(s)"
            }
        }
    }

    struct Entry: Equatable {
        var path: String
        var isDirectory: Bool
        var method: UInt16
        var crc32: UInt32
        var compressedSize: UInt64
        var uncompressedSize: UInt64
        var localHeaderOffset: UInt64
    }

    var limits = Limits()

    /// Lists and validates entries without extracting.
    func entries(in data: Data) throws -> [Entry] {
        let bytes = [UInt8](data)
        guard bytes.count >= 22 else { throw ZipError.notAZip }

        // Locate End Of Central Directory (signature 0x06054b50) within the last 64 KiB + 22 bytes.
        let searchStart = max(0, bytes.count - (0xFFFF + 22))
        var eocd: Int?
        var i = bytes.count - 22
        while i >= searchStart {
            if readU32(bytes, i) == 0x0605_4B50 { eocd = i; break }
            i -= 1
        }
        guard let eocd else { throw ZipError.notAZip }

        let totalEntries = Int(readU16(bytes, eocd + 10))
        let cdSize = Int(readU32(bytes, eocd + 12))
        let cdOffset = Int(readU32(bytes, eocd + 16))
        if totalEntries == 0xFFFF || cdOffset == 0xFFFF_FFFF { throw ZipError.unsupported("ZIP64") }
        if totalEntries > limits.maxEntries { throw ZipError.limitExceeded("too many entries (\(totalEntries))") }
        guard cdOffset + cdSize <= eocd else { throw ZipError.corrupt("central directory out of range") }

        var result: [Entry] = []
        var seen = Set<String>()
        var total: UInt64 = 0
        var p = cdOffset
        for _ in 0..<totalEntries {
            guard p + 46 <= bytes.count, readU32(bytes, p) == 0x0201_4B50 else {
                throw ZipError.corrupt("bad central directory header")
            }
            let versionMadeBy = readU16(bytes, p + 4)
            let flags = readU16(bytes, p + 8)
            let method = readU16(bytes, p + 10)
            let crc = readU32(bytes, p + 16)
            let compressed = UInt64(readU32(bytes, p + 20))
            let uncompressed = UInt64(readU32(bytes, p + 24))
            let nameLength = Int(readU16(bytes, p + 28))
            let extraLength = Int(readU16(bytes, p + 30))
            let commentLength = Int(readU16(bytes, p + 32))
            let externalAttributes = readU32(bytes, p + 38)
            let localOffset = UInt64(readU32(bytes, p + 42))
            guard p + 46 + nameLength <= bytes.count else { throw ZipError.corrupt("name out of range") }
            let nameBytes = Array(bytes[(p + 46)..<(p + 46 + nameLength)])
            p += 46 + nameLength + extraLength + commentLength

            if flags & 0x1 != 0 { throw ZipError.unsupported("encrypted entries") }
            if compressed == 0xFFFF_FFFF || uncompressed == 0xFFFF_FFFF || localOffset == 0xFFFF_FFFF {
                throw ZipError.unsupported("ZIP64")
            }
            // Unix mode lives in the high 16 bits when created on Unix (host 3).
            if versionMadeBy >> 8 == 3 {
                let mode = (externalAttributes >> 16) & 0o170000
                if mode == 0o120000 { throw ZipError.unsafePath("symlink entries are not allowed") }
            }
            if nameBytes.contains(0) { throw ZipError.unsafePath("NUL in name") }
            let rawName = String(decoding: nameBytes, as: UTF8.self)
            let isDirectory = rawName.hasSuffix("/")
            let path = try Self.sanitize(rawName)

            if Self.isJunk(path) { continue }
            if path.isEmpty { continue }
            if !isDirectory {
                guard method == 0 || method == 8 else { throw ZipError.unsupported("compression method \(method)") }
                if method == 0 && compressed != uncompressed { throw ZipError.corrupt("stored size mismatch") }
                if compressed > 0, uncompressed / max(compressed, 1) > limits.maxCompressionRatio,
                   uncompressed > 1024 * 1024 {
                    throw ZipError.limitExceeded("suspicious compression ratio for \(path)")
                }
                total += uncompressed
                if total > limits.maxTotalUncompressedBytes {
                    throw ZipError.limitExceeded("total uncompressed size")
                }
            }
            let key = path.lowercased()
            if !isDirectory && seen.contains(key) { throw ZipError.corrupt("duplicate entry \(path)") }
            seen.insert(key)
            result.append(Entry(path: path, isDirectory: isDirectory, method: method, crc32: crc,
                                compressedSize: compressed, uncompressedSize: uncompressed,
                                localHeaderOffset: localOffset))
        }
        return result
    }

    /// Extracts the archive into `destination`, which must already exist.
    /// Returns the number of files written.
    @discardableResult
    func extract(_ data: Data, to destination: URL) throws -> Int {
        let bytes = [UInt8](data)
        let fm = FileManager.default
        let root = destination.standardizedFileURL.resolvingSymlinksInPath()
        var written = 0

        for entry in try entries(in: data) {
            let target = root.appendingPathComponent(entry.path, isDirectory: entry.isDirectory)
            // Defense in depth: final path must stay inside the root.
            guard target.standardizedFileURL.path.hasPrefix(root.path + "/") else {
                throw ZipError.unsafePath(entry.path)
            }
            if entry.isDirectory {
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
                continue
            }

            let local = Int(entry.localHeaderOffset)
            guard local + 30 <= bytes.count, readU32(bytes, local) == 0x0403_4B50 else {
                throw ZipError.corrupt("bad local header for \(entry.path)")
            }
            let nameLength = Int(readU16(bytes, local + 26))
            let extraLength = Int(readU16(bytes, local + 28))
            let start = local + 30 + nameLength + extraLength
            let end = start + Int(entry.compressedSize)
            guard start <= end, end <= bytes.count else { throw ZipError.corrupt("data out of range for \(entry.path)") }

            let contents: Data
            if entry.method == 0 {
                contents = Data(bytes[start..<end])
            } else {
                contents = try Self.inflate(Array(bytes[start..<end]), expectedSize: Int(entry.uncompressedSize), name: entry.path)
            }
            guard CRC32.checksum(contents) == entry.crc32 else {
                throw ZipError.corrupt("CRC mismatch for \(entry.path)")
            }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try contents.write(to: target, options: .atomic)
            written += 1
        }
        return written
    }

    // MARK: - Helpers

    /// Normalizes an entry name into a safe relative path, or throws.
    static func sanitize(_ name: String) throws -> String {
        if name.contains("\\") { throw ZipError.unsafePath(name) }
        if name.hasPrefix("/") { throw ZipError.unsafePath(name) }
        var components: [String] = []
        for component in name.split(separator: "/", omittingEmptySubsequences: true) {
            if component == "." { continue }
            if component == ".." { throw ZipError.unsafePath(name) }
            if component.contains(":") && components.isEmpty && component.count == 2 {
                throw ZipError.unsafePath(name) // e.g. "C:"
            }
            components.append(String(component))
        }
        return components.joined(separator: "/")
    }

    /// macOS Finder metadata that should never be deployed.
    static func isJunk(_ path: String) -> Bool {
        path.hasPrefix("__MACOSX/") || path == "__MACOSX"
            || path.split(separator: "/").last == ".DS_Store"
    }

    private static func inflate(_ input: [UInt8], expectedSize: Int, name: String) throws -> Data {
        if expectedSize == 0 { return Data() }
        guard !input.isEmpty else { throw ZipError.corrupt("empty deflate stream for \(name)") }
        // +1 so an over-long stream (size lie) is detectable.
        var output = [UInt8](repeating: 0, count: expectedSize + 1)
        let decoded = input.withUnsafeBufferPointer { src in
            output.withUnsafeMutableBufferPointer { dst in
                // COMPRESSION_ZLIB is raw DEFLATE (RFC 1951), which is what ZIP uses.
                compression_decode_buffer(dst.baseAddress!, dst.count, src.baseAddress!, src.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard decoded == expectedSize else {
            throw ZipError.corrupt("inflate size mismatch for \(name)")
        }
        return Data(output[0..<decoded])
    }

    private func readU16(_ b: [UInt8], _ o: Int) -> UInt16 {
        guard o + 2 <= b.count else { return 0 }
        return UInt16(b[o]) | UInt16(b[o + 1]) << 8
    }

    private func readU32(_ b: [UInt8], _ o: Int) -> UInt32 {
        guard o + 4 <= b.count else { return 0 }
        return UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
    }
}

/// CRC-32 (IEEE 802.3), as used by ZIP.
nonisolated enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func checksum(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        data.withUnsafeBytes { raw in
            for byte in raw { crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        }
        return crc ^ 0xFFFF_FFFF
    }
}
