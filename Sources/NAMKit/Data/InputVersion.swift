import CryptoKit
import Foundation

/// Which standard NAM capture signal a file is. Port of `_detect_input_version` in
/// neural-amp-modeler's `nam/train/core.py`.
public struct InputVersion: Equatable, Sendable, CustomStringConvertible {
    public var major: Int
    public var minor: Int
    public var patch: Int
    public var strongMatch: Bool
    public var description: String { "\(major).\(minor).\(patch)" }
}

public enum InputVersionDetector {
    private static let strongHashes: [String: (Int, Int, Int)] = [
        "4d54a958861bf720ec4637f43d44a7ef": (1, 0, 0),
        "7c3b6119c74465f79d96c761a0e27370": (1, 1, 1),
        "ede3b9d82135ce10c7ace3bb27469422": (2, 0, 0),
        "36cd1af62985c2fac3e654333e36431e": (3, 0, 0),
        "80e224bd5622fd6153ff1fd9f34cb3bd": (4, 0, 0),  // Proteus
    ]

    static func md5Hex(_ data: Data) -> String {
        Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// MD5 of float64 little-endian bytes, matching `hashlib.md5(np_array)`.
    static func md5Hex(_ samples: ArraySlice<Double>) -> String {
        var hasher = Insecure.MD5()
        samples.withUnsafeBufferPointer { buf in
            hasher.update(bufferPointer: UnsafeRawBufferPointer(buf))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// - Parameters:
    ///   - fileData: The raw bytes of the input file (for the strong hash), if available.
    ///   - samples: The input's samples as read by `WAV.read`.
    public static func detect(fileData: Data?, samples: [Double], sampleRate: Int) -> InputVersion? {
        if let fileData, let v = strongHashes[md5Hex(fileData)] {
            return InputVersion(major: v.0, minor: v.1, patch: v.2, strongMatch: true)
        }
        // Weak match on the v3 layout: first 17 s and last 9 s of audio.
        if sampleRate == 48_000, samples.count > 26 * 48_000 {
            let start = md5Hex(samples[0..<(17 * 48_000)])
            let end = md5Hex(samples[(samples.count - 9 * 48_000)...])
            if start == "dadb5d62f6c3973a59bf01439799809b", end == "8458126969a3f9d8e19a53554eb1fd52" {
                return InputVersion(major: 3, minor: 0, patch: 0, strongMatch: false)
            }
        }
        return nil
    }
}
