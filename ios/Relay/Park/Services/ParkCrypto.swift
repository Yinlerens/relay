import CommonCrypto
import CryptoKit
import Foundation
import Security

enum ParkCryptoError: LocalizedError {
    case invalidArguments(String)
    case unsupportedOperation(String)
    case cryptoFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidArguments(let msg), .unsupportedOperation(let msg), .cryptoFailed(let msg):
            return msg
        }
    }
}

enum ParkCrypto {
    /// Entry point for `Park.__native.crypto(op, args)` inside `park_runtime.js`.
    static func execute(op: String, args: [String: Any]) throws -> Any {
        switch op {
        case "randomBytes":
            guard let length = ParkJSON.int(args["length"]), (1...65536).contains(length) else {
                throw ParkCryptoError.invalidArguments("随机字节长度无效")
            }
            var bytes = [UInt8](repeating: 0, count: length)
            let status = SecRandomCopyBytes(kSecRandomDefault, length, &bytes)
            guard status == errSecSuccess else {
                throw ParkCryptoError.cryptoFailed("系统随机数生成失败")
            }
            return bytes.map { Int($0) }

        case "digestBytes":
            guard let alg = ParkJSON.string(args["algorithm"]),
                  let rawArr = args["bytes"] as? [Any],
                  rawArr.count <= 2_097_152 else {
                throw ParkCryptoError.invalidArguments("摘要数据无效")
            }
            var buffer = [UInt8]()
            buffer.reserveCapacity(rawArr.count)
            for elem in rawArr {
                guard let v = ParkJSON.int(elem), (0...255).contains(v) else {
                    throw ParkCryptoError.invalidArguments("摘要字节超出范围")
                }
                buffer.append(UInt8(v))
            }
            let data = Data(buffer)
            switch alg.lowercased() {
            case "sha1":
                return Array(Insecure.SHA1.hash(data: data)).map { Int($0) }
            case "sha256":
                return Array(SHA256.hash(data: data)).map { Int($0) }
            default:
                throw ParkCryptoError.invalidArguments("不支持的摘要算法 \(alg)")
            }

        case "md5Hex":
            if let batch = args["text"] as? [Any] {
                return batch.map { item in
                    md5Hex(ParkJSON.string(item) ?? "")
                }
            }
            let text = ParkJSON.string(args["text"]) ?? ""
            return md5Hex(text)

        case "sha256Hex":
            let text = ParkJSON.string(args["text"]) ?? ""
            return sha256Hex(text)

        case "hmacSha256Hex":
            guard let key = ParkJSON.string(args["key"]),
                  let text = ParkJSON.string(args["text"]) else {
                throw ParkCryptoError.invalidArguments("HMAC-SHA256 参数无效")
            }
            return hmacSha256Hex(key: key, text: text)

        case "aesEcbDecrypt":
            guard let b64 = ParkJSON.string(args["base64"]),
                  let key = ParkJSON.string(args["key"]) else {
                throw ParkCryptoError.invalidArguments("AES-ECB 参数无效")
            }
            return try aesEcbDecrypt(base64: b64, key: key)

        case "aesGcmEncrypt":
            return try aesGcm(encrypt: true, args: args)

        case "aesGcmDecrypt":
            return try aesGcm(encrypt: false, args: args)

        case "uuid":
            return UUID().uuidString.lowercased()

        default:
            throw ParkCryptoError.unsupportedOperation("不支持的加密操作: \(op)")
        }
    }

    // MARK: - Primitives

    static func md5Hex(_ text: String) -> String {
        let digest = Insecure.MD5.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func hmacSha256Hex(key: String, text: String) -> String {
        let symKey = SymmetricKey(data: Data(key.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: symKey)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    static func aesEcbDecrypt(base64: String, key: String) throws -> String {
        let cleaned = base64.replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: "\r", with: "")
        guard let cipherData = Data(base64Encoded: cleaned) else {
            throw ParkCryptoError.invalidArguments("AES-ECB Base64 无效")
        }
        let keyData = Data(key.utf8)
        guard [kCCKeySizeAES128, kCCKeySizeAES192, kCCKeySizeAES256].contains(keyData.count) else {
            throw ParkCryptoError.invalidArguments("AES-ECB 密钥长度无效 (\(keyData.count))")
        }
        guard !cipherData.isEmpty, cipherData.count % kCCBlockSizeAES128 == 0 else {
            throw ParkCryptoError.invalidArguments("AES-ECB 密文长度不是 16 的倍数")
        }

        var outBuffer = [UInt8](repeating: 0, count: cipherData.count + kCCBlockSizeAES128)
        var outMoved: Int = 0

        let status = cipherData.withUnsafeBytes { cipherPtr in
            keyData.withUnsafeBytes { keyPtr in
                CCCrypt(
                    CCOperation(kCCDecrypt),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCOptions(kCCOptionECBMode),
                    keyPtr.baseAddress,
                    keyData.count,
                    nil,
                    cipherPtr.baseAddress,
                    cipherData.count,
                    &outBuffer,
                    outBuffer.count,
                    &outMoved
                )
            }
        }
        guard status == kCCSuccess else {
            throw ParkCryptoError.cryptoFailed("AES-ECB 解密失败 (\(status))")
        }

        var plain = Array(outBuffer.prefix(outMoved))
        if let last = plain.last {
            let pad = Int(last)
            if pad >= 1 && pad <= 16 && plain.count >= pad {
                let tail = plain.suffix(pad)
                if tail.allSatisfy({ $0 == last }) {
                    plain.removeLast(pad)
                }
            } else if last == 0 {
                while plain.last == 0 { plain.removeLast() }
            }
        }
        if let utf8 = String(bytes: plain, encoding: .utf8) {
            return utf8
        }
        return String(decoding: plain, as: UTF8.self)
    }

    /// AES-CBC with PKCS#7 padding used by `imageDecrypt` (`feed51cg`, `drama91`, `huangdou`, etc.).
    static func aesCbcDecryptBytes(data: Data, key: String, iv: String) throws -> Data {
        let keyData = Data(key.utf8)
        let ivData = Data(iv.utf8)
        guard [kCCKeySizeAES128, kCCKeySizeAES192, kCCKeySizeAES256].contains(keyData.count),
              ivData.count == kCCBlockSizeAES128,
              !data.isEmpty else {
            throw ParkCryptoError.invalidArguments("AES-CBC 图片解密参数无效")
        }

        var outBuffer = [UInt8](repeating: 0, count: data.count + kCCBlockSizeAES128)
        var outMoved: Int = 0

        let status = data.withUnsafeBytes { cipherPtr in
            keyData.withUnsafeBytes { keyPtr in
                ivData.withUnsafeBytes { ivPtr in
                    CCCrypt(
                        CCOperation(kCCDecrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionPKCS7Padding),
                        keyPtr.baseAddress,
                        keyData.count,
                        ivPtr.baseAddress,
                        cipherPtr.baseAddress,
                        data.count,
                        &outBuffer,
                        outBuffer.count,
                        &outMoved
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            throw ParkCryptoError.cryptoFailed("AES-CBC 解密失败 (\(status))")
        }
        return Data(outBuffer.prefix(outMoved))
    }

    private static func aesGcm(encrypt: Bool, args: [String: Any]) throws -> [Int] {
        let keyData = try decodeHex(args["key"], allowedLengths: [16, 24, 32], maxBytes: 32, allowEmpty: false)
        let ivData = try decodeHex(args["iv"], allowedLengths: [12], maxBytes: 12, allowEmpty: false)
        let payloadData = try decodeHex(
            args[encrypt ? "plaintext" : "ciphertext"],
            allowedLengths: nil,
            maxBytes: encrypt ? 4080 : 4096,
            allowEmpty: encrypt
        )
        let aadData: Data
        if args["aad"] == nil || args["aad"] is NSNull {
            aadData = Data()
        } else {
            aadData = try decodeHex(args["aad"], allowedLengths: nil, maxBytes: 4096, allowEmpty: true)
        }

        let symKey = SymmetricKey(data: keyData)
        let nonce = try AES.GCM.Nonce(data: ivData)

        if encrypt {
            let sealed = try AES.GCM.seal(payloadData, using: symKey, nonce: nonce, authenticating: aadData)
            var out = Data(sealed.ciphertext)
            out.append(sealed.tag)
            return out.map { Int($0) }
        } else {
            guard payloadData.count >= 16 else {
                throw ParkCryptoError.invalidArguments("AES-GCM 密文长度不足 16 字节")
            }
            let cipher = payloadData.prefix(payloadData.count - 16)
            let tag = payloadData.suffix(16)
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: cipher, tag: tag)
            let opened = try AES.GCM.open(box, using: symKey, authenticating: aadData)
            return opened.map { Int($0) }
        }
    }

    static func decodeHex(
        _ raw: Any?,
        allowedLengths: [Int]?,
        maxBytes: Int,
        allowEmpty: Bool
    ) throws -> Data {
        guard let hex = raw as? String else {
            throw ParkCryptoError.invalidArguments("十六进制参数缺失")
        }
        if hex.isEmpty {
            if allowEmpty { return Data() }
            throw ParkCryptoError.invalidArguments("十六进制参数不能为空")
        }
        guard hex.count % 2 == 0, hex.count <= maxBytes * 2 else {
            throw ParkCryptoError.invalidArguments("十六进制参数长度无效")
        }
        let byteLen = hex.count / 2
        if let allowedLengths, !allowedLengths.contains(byteLen) {
            throw ParkCryptoError.invalidArguments("十六进制密钥或 IV 长度无效")
        }
        var data = Data(capacity: byteLen)
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            guard let b = UInt8(hex[idx..<next], radix: 16) else {
                throw ParkCryptoError.invalidArguments("无效的十六进制字符")
            }
            data.append(b)
            idx = next
        }
        return data
    }
}
