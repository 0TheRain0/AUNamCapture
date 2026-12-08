import Foundation

/// Format details of a WAV file.
public struct WAVInfo: Equatable, Sendable {
    public var sampleRate: Int
    public var channels: Int
    public var bitsPerSample: Int
    public var isFloat: Bool
    public var frameCount: Int
}

public enum WAVError: Error, LocalizedError {
    case notRIFF
    case missingChunk(String)
    case unsupportedFormat(String)

    public var errorDescription: String? {
        switch self {
        case .notRIFF: return "Not a RIFF/WAVE file."
        case .missingChunk(let c): return "WAV file has no '\(c)' chunk."
        case .unsupportedFormat(let s): return "Unsupported WAV format: \(s)"
        }
    }
}

/// Minimal WAV reader/writer.
///
/// Integer PCM is scaled by 2^(bits-1), exactly like NAM's `wav_to_np`, so hashes and
/// data checks computed on the samples match the Python trainer.
public enum WAV {
    /// Reads channel 0 as Double samples.
    public static func read(url: URL) throws -> (samples: [Double], info: WAVInfo) {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        return try read(data: data)
    }

    public static func read(data: Data) throws -> (samples: [Double], info: WAVInfo) {
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard raw.count >= 12,
                  String(bytes: raw[0..<4], encoding: .ascii) == "RIFF",
                  String(bytes: raw[8..<12], encoding: .ascii) == "WAVE"
            else { throw WAVError.notRIFF }

            func u16(_ o: Int) -> Int { Int(raw.loadUnaligned(fromByteOffset: o, as: UInt16.self).littleEndian) }
            func u32(_ o: Int) -> Int { Int(raw.loadUnaligned(fromByteOffset: o, as: UInt32.self).littleEndian) }

            var offset = 12
            var formatTag = -1
            var channels = 0
            var sampleRate = 0
            var bits = 0
            var dataRange: Range<Int>?
            while offset + 8 <= raw.count {
                let id = String(bytes: raw[offset..<offset + 4], encoding: .ascii) ?? ""
                var size = u32(offset + 4)
                let body = offset + 8
                if body + size > raw.count { size = raw.count - body }  // tolerate truncated files
                if id == "fmt " {
                    formatTag = u16(body)
                    channels = u16(body + 2)
                    sampleRate = u32(body + 4)
                    bits = u16(body + 14)
                    if formatTag == 0xFFFE, size >= 26 {
                        formatTag = u16(body + 24)  // first two bytes of the sub-format GUID
                    }
                } else if id == "data" {
                    dataRange = body..<(body + size)
                }
                offset = body + size + (size & 1)
            }
            guard formatTag >= 0 else { throw WAVError.missingChunk("fmt ") }
            guard let dataRange else { throw WAVError.missingChunk("data") }
            guard channels >= 1 else { throw WAVError.unsupportedFormat("0 channels") }
            let isFloat = formatTag == 3
            guard formatTag == 1 || isFloat else {
                throw WAVError.unsupportedFormat("format tag \(formatTag)")
            }
            let bytesPerSample = bits / 8
            let frameBytes = bytesPerSample * channels
            let frames = dataRange.count / frameBytes
            var out = [Double](repeating: 0, count: frames)
            let base = dataRange.lowerBound
            switch (isFloat, bits) {
            case (false, 16):
                let scale = 1.0 / 32768.0
                for i in 0..<frames {
                    let v = Int16(bitPattern: UInt16(u16(base + i * frameBytes)))
                    out[i] = Double(v) * scale
                }
            case (false, 24):
                let scale = 1.0 / 8_388_608.0
                for i in 0..<frames {
                    let o = base + i * frameBytes
                    let b0 = Int32(raw[o]), b1 = Int32(raw[o + 1]), b2 = Int32(raw[o + 2])
                    var v = b0 | (b1 << 8) | (b2 << 16)
                    if v & 0x80_0000 != 0 { v -= 0x100_0000 }
                    out[i] = Double(v) * scale
                }
            case (false, 32):
                let scale = 1.0 / 2_147_483_648.0
                for i in 0..<frames {
                    let v = Int32(bitPattern: UInt32(u32(base + i * frameBytes)))
                    out[i] = Double(v) * scale
                }
            case (true, 32):
                for i in 0..<frames {
                    let bitsV = UInt32(u32(base + i * frameBytes))
                    out[i] = Double(Float(bitPattern: bitsV))
                }
            case (true, 64):
                for i in 0..<frames {
                    let v = raw.loadUnaligned(fromByteOffset: base + i * frameBytes, as: UInt64.self)
                    out[i] = Double(bitPattern: UInt64(littleEndian: v))
                }
            default:
                throw WAVError.unsupportedFormat("\(bits)-bit \(isFloat ? "float" : "PCM")")
            }
            let info = WAVInfo(sampleRate: sampleRate, channels: channels, bitsPerSample: bits,
                               isFloat: isFloat, frameCount: frames)
            return (out, info)
        }
    }

    /// Writes mono integer PCM (default 24-bit), clipping to [-1, 1] like NAM's `np_to_wav`.
    public static func write<S: Collection>(url: URL, samples: S, sampleRate: Int, bitsPerSample: Int = 24) throws
    where S.Element: BinaryFloatingPoint {
        precondition([16, 24, 32].contains(bitsPerSample))
        let bytesPerSample = bitsPerSample / 8
        let dataSize = samples.count * bytesPerSample
        var d = Data(capacity: 44 + dataSize)
        func put32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func put16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); put32(UInt32(36 + dataSize))
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); put32(16)
        put16(1); put16(1); put32(UInt32(sampleRate))
        put32(UInt32(sampleRate * bytesPerSample)); put16(UInt16(bytesPerSample)); put16(UInt16(bitsPerSample))
        d.append(contentsOf: Array("data".utf8)); put32(UInt32(dataSize))
        let full = Double(Int64(1) << (bitsPerSample - 1))
        var bytes = [UInt8](repeating: 0, count: dataSize)
        var o = 0
        for s in samples {
            let x = min(max(Double(s), -1.0), 1.0)
            // numpy's astype(int32) truncates toward zero; keep the max value in range.
            let v = Int64(min(x * full, full - 1).rounded(.towardZero))
            let u = UInt64(bitPattern: v)
            for b in 0..<bytesPerSample { bytes[o + b] = UInt8(truncatingIfNeeded: u >> (8 * b)) }
            o += bytesPerSample
        }
        d.append(contentsOf: bytes)
        try d.write(to: url, options: .atomic)
    }
}
