import Foundation

func bigEndianUInt32(_ value: UInt32) -> Data {
    var bigEndian = value.bigEndian
    return Data(bytes: &bigEndian, count: MemoryLayout<UInt32>.size)
}

func readBigEndianUInt32(_ data: Data, _ offset: Int) -> UInt32 {
    let bytes = [UInt8](data[offset..<(offset + 4)])
    return UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3])
}

let pngSignature = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

/// Point sizes Dock and Launch Services select from a modern ICNS.
let expectedPixels: [String: Int] = [
    "icp4": 16,
    "icp5": 32,
    "icp6": 64,
    "ic07": 128,
    "ic08": 256,
    "ic09": 512,
    "ic10": 1024,
    "ic11": 32,
    "ic12": 64,
    "ic13": 256,
    "ic14": 512
]

struct Chunk {
    var type: String
    var payload: Data
    var elementSize: UInt32 { UInt32(payload.count + 8) }
}

func pngPixelSize(_ png: Data) -> (Int, Int)? {
    guard png.count >= 24, png.prefix(8) == pngSignature else { return nil }
    guard String(data: png.subdata(in: 12..<16), encoding: .ascii) == "IHDR" else { return nil }
    let width = Int(readBigEndianUInt32(png, 16))
    let height = Int(readBigEndianUInt32(png, 20))
    guard width > 0, height > 0 else { return nil }
    return (width, height)
}

func fail(_ message: String) -> Never {
    fputs("\(message)\n", stderr)
    exit(1)
}

/// Walk an ICNS container. A Dock-trusted file has a matching length, a TOC
/// whose entries describe the following chunks, and PNG payloads whose IHDR
/// size matches the OSType.
func verifyICNS(_ data: Data) -> String? {
    guard data.count >= 8, String(data: data.prefix(4), encoding: .ascii) == "icns" else {
        return "missing icns magic"
    }
    let declared = Int(readBigEndianUInt32(data, 4))
    guard declared == data.count else {
        return "icns length \(declared) does not match file size \(data.count)"
    }
    var offset = 8
    var chunks: [Chunk] = []
    while offset + 8 <= data.count {
        let typeData = data.subdata(in: offset..<(offset + 4))
        guard let type = String(data: typeData, encoding: .ascii), type.count == 4 else {
            return "bad chunk type at \(offset)"
        }
        let elementSize = Int(readBigEndianUInt32(data, offset + 4))
        guard elementSize >= 8, offset + elementSize <= data.count else {
            return "chunk \(type) size \(elementSize) runs past the file"
        }
        let payload = data.subdata(in: (offset + 8)..<(offset + elementSize))
        chunks.append(Chunk(type: type, payload: payload))
        offset += elementSize
    }
    guard offset == data.count else { return "trailing \(data.count - offset) bytes" }
    guard let tocIndex = chunks.firstIndex(where: { $0.type == "TOC " }) else {
        return "missing TOC chunk"
    }
    guard tocIndex == 0 else { return "TOC is not the first chunk" }
    let toc = chunks[0].payload
    guard toc.count % 8 == 0 else { return "TOC length is not a multiple of 8" }
    var listed: [(String, UInt32)] = []
    var cursor = 0
    while cursor + 8 <= toc.count {
        let type = String(data: toc.subdata(in: cursor..<(cursor + 4)), encoding: .ascii) ?? ""
        let size = readBigEndianUInt32(toc, cursor + 4)
        listed.append((type, size))
        cursor += 8
    }
    let body = Array(chunks.dropFirst())
    guard listed.count == body.count else {
        return "TOC lists \(listed.count) chunks but the file has \(body.count)"
    }
    var sawLarge = false
    for (entry, chunk) in zip(listed, body) {
        guard entry.0 == chunk.type else {
            return "TOC type \(entry.0) does not match chunk \(chunk.type)"
        }
        guard entry.1 == chunk.elementSize else {
            return "TOC size for \(chunk.type) is \(entry.1), chunk is \(chunk.elementSize)"
        }
        if expectedPixels[chunk.type] != nil {
            guard let pixels = pngPixelSize(chunk.payload) else {
                return "\(chunk.type) is not a PNG"
            }
            guard pixels.0 == pixels.1, pixels.0 == expectedPixels[chunk.type] else {
                return "\(chunk.type) is \(pixels.0)x\(pixels.1), expected \(expectedPixels[chunk.type] ?? 0)"
            }
            if pixels.0 >= 256 { sawLarge = true }
        }
    }
    guard sawLarge else { return "no 256px or larger PNG representation" }
    return nil
}

func writeICNS(chunks: [Chunk]) -> Data {
    var toc = Data()
    for chunk in chunks {
        guard let type = chunk.type.data(using: .ascii), type.count == 4 else { continue }
        toc.append(type)
        toc.append(bigEndianUInt32(chunk.elementSize))
    }
    var body = Data("TOC ".utf8)
    body.append(bigEndianUInt32(UInt32(toc.count + 8)))
    body.append(toc)
    for chunk in chunks {
        guard let type = chunk.type.data(using: .ascii) else { continue }
        body.append(type)
        body.append(bigEndianUInt32(chunk.elementSize))
        body.append(chunk.payload)
    }
    var result = Data("icns".utf8)
    result.append(bigEndianUInt32(UInt32(body.count + 8)))
    result.append(body)
    return result
}

let args = CommandLine.arguments
if args.count == 3, args[1] == "--verify" {
    let url = URL(fileURLWithPath: args[2])
    guard let data = try? Data(contentsOf: url) else { fail("unreadable icns: \(url.path)") }
    if let error = verifyICNS(data) { fail(error) }
    print("valid icns \(url.path) (\(data.count) bytes)")
    exit(0)
}

guard args.count == 3 else {
    fail("usage: make_icns <iconset-directory> <output.icns> | make_icns --verify <file.icns>")
}

let iconset = URL(fileURLWithPath: args[1], isDirectory: true)
let output = URL(fileURLWithPath: args[2])
let entries: [(type: String, file: String)] = [
    ("icp4", "icon_16x16.png"),
    ("ic11", "icon_16x16@2x.png"),
    ("icp5", "icon_32x32.png"),
    ("ic12", "icon_32x32@2x.png"),
    ("icp6", "icon_32x32@2x.png"),
    ("ic07", "icon_128x128.png"),
    ("ic13", "icon_128x128@2x.png"),
    ("ic08", "icon_256x256.png"),
    ("ic14", "icon_256x256@2x.png"),
    ("ic09", "icon_512x512.png"),
    ("ic10", "icon_512x512@2x.png")
]

var chunks: [Chunk] = []
for entry in entries {
    let fileURL = iconset.appendingPathComponent(entry.file)
    guard let png = try? Data(contentsOf: fileURL) else {
        fail("missing icon asset: \(fileURL.path)")
    }
    guard let pixels = pngPixelSize(png) else { fail("\(entry.file) is not a PNG") }
    let expected = expectedPixels[entry.type] ?? -1
    guard pixels.0 == expected, pixels.1 == expected else {
        fail("\(entry.file) is \(pixels.0)x\(pixels.1), \(entry.type) needs \(expected)x\(expected)")
    }
    chunks.append(Chunk(type: entry.type, payload: png))
}

let result = writeICNS(chunks: chunks)
if let error = verifyICNS(result) { fail(error) }
do {
    try result.write(to: output, options: .atomic)
    print(output.path)
} catch {
    fail("failed to write ICNS: \(error.localizedDescription)")
}
