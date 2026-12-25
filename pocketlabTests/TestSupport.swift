import Compression
import Foundation
@testable import pocketlab

/// Builds ZIP archives in memory for tests.
struct ZipBuilder {
    struct Entry {
        var path: String
        var data: Data
        var deflate = false
        var symlink = false
        var corruptCRC = false
    }

    var entries: [Entry] = []

    mutating func add(_ path: String, _ text: String, deflate: Bool = false) {
        entries.append(Entry(path: path, data: Data(text.utf8), deflate: deflate))
    }

    func build() -> Data {
        var out = Data()
        var central = Data()
        for entry in entries {
            let offset = UInt32(out.count)
            let name = Data(entry.path.utf8)
            let compressed = entry.deflate ? Self.deflate(entry.data) : entry.data
            var crc = CRC32.checksum(entry.data)
            if entry.corruptCRC { crc ^= 0xFFFF }
            let method: UInt16 = entry.deflate ? 8 : 0

            out.append(u32(0x0403_4B50)); out.append(u16(20)); out.append(u16(0)); out.append(u16(method))
            out.append(u16(0)); out.append(u16(0)); out.append(u32(crc))
            out.append(u32(UInt32(compressed.count))); out.append(u32(UInt32(entry.data.count)))
            out.append(u16(UInt16(name.count))); out.append(u16(0)); out.append(name); out.append(compressed)

            let mode: UInt32 = entry.symlink ? 0o120777 : 0o100644
            central.append(u32(0x0201_4B50)); central.append(u16(0x031E)); central.append(u16(20)); central.append(u16(0))
            central.append(u16(method)); central.append(u16(0)); central.append(u16(0)); central.append(u32(crc))
            central.append(u32(UInt32(compressed.count))); central.append(u32(UInt32(entry.data.count)))
            central.append(u16(UInt16(name.count))); central.append(u16(0)); central.append(u16(0))
            central.append(u16(0)); central.append(u16(0)); central.append(u32(mode << 16)); central.append(u32(offset))
            central.append(name)
        }
        let cdOffset = UInt32(out.count)
        out.append(central)
        out.append(u32(0x0605_4B50)); out.append(u16(0)); out.append(u16(0))
        out.append(u16(UInt16(entries.count))); out.append(u16(UInt16(entries.count)))
        out.append(u32(UInt32(central.count))); out.append(u32(cdOffset)); out.append(u16(0))
        return out
    }

    private func u16(_ v: UInt16) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
    private func u32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }

    static func deflate(_ data: Data) -> Data {
        var output = [UInt8](repeating: 0, count: data.count + 1024)
        let count = data.withUnsafeBytes { src in
            compression_encode_buffer(&output, output.count, src.bindMemory(to: UInt8.self).baseAddress!, data.count, nil, COMPRESSION_ZLIB)
        }
        return Data(output[0..<count])
    }
}

/// A fresh temporary directory, removed by the caller via `cleanup()`.
struct TempDir {
    let url: URL

    init() {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("pocketlab-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func write(_ relative: String, _ text: String) {
        let file = url.appendingPathComponent(relative)
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(text.utf8).write(to: file)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: url)
    }
}

func makeRequest(_ method: String = "GET", _ target: String, host: String = "localhost",
                 headers: [(String, String)] = [], body: Data = Data()) -> HTTPRequest {
    var request = HTTPRequest(method: method, target: target)
    request.headers["Host"] = host
    for (name, value) in headers { request.headers.add(name, value) }
    request.body = body
    return request
}

extension HTTPResponse {
    var bodyData: Data {
        switch body {
        case .data(let data): return data
        case .file(let url, let offset, let length):
            guard let handle = try? FileHandle(forReadingFrom: url) else { return Data() }
            defer { try? handle.close() }
            try? handle.seek(toOffset: offset)
            return (try? handle.read(upToCount: Int(length))) ?? Data()
        case .stream: return Data()
        }
    }

    var bodyText: String { String(decoding: bodyData, as: UTF8.self) }
}
