import CommonCrypto
import CoreFoundation
import UIKit
import XCTest
@testable import Relay

final class ParkTests: XCTestCase {
    @MainActor
    func testDefaultCategoryIsNovelAndTavernSourcesExcluded() {
        XCTAssertEqual(ParkDomainCategory.defaultCategory, .novel)
        XCTAssertEqual(ParkDomainCategory.allCases.first, .novel)
        XCTAssertFalse(ParkDomainCategory.allCases.map(\.rawValue).contains("tavern"))

        let store = ParkStore()
        XCTAssertEqual(store.selectedCategory, .novel)
        XCTAssertGreaterThanOrEqual(store.allSources.count, 95)
        XCTAssertFalse(store.allSources.contains(where: { $0.isTavern }))
        XCTAssertNil(store.entry(for: "chub"))
        XCTAssertNil(store.entry(for: "character_tavern"))
        XCTAssertNil(store.entry(for: "risu_realm"))

        let novelKeys = Set(store.sources(for: .novel).map(\.key))
        XCTAssertTrue(novelKeys.contains("cool18"))
        XCTAssertTrue(novelKeys.contains("book18"))
        XCTAssertTrue(novelKeys.contains("literotica"))
    }

    func testParkCryptoOperationsRoundtrip() throws {
        // 1. Single & batch MD5
        XCTAssertEqual(ParkCrypto.md5Hex("abc"), "900150983cd24fb0d6963f7d28e17f72")
        let batchOut = try ParkCrypto.execute(op: "md5Hex", args: ["text": ["abc", "123"]]) as? [String]
        XCTAssertEqual(batchOut, [
            "900150983cd24fb0d6963f7d28e17f72",
            "202cb962ac59075b964b07152d234b70",
        ])

        // 2. SHA-256 & HMAC-SHA256
        XCTAssertEqual(
            ParkCrypto.sha256Hex("hello"),
            "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
        )
        XCTAssertEqual(
            ParkCrypto.hmacSha256Hex(key: "secret", text: "message"),
            "8b5f48702995c1598c573db1e21866a9b825d4a794d169d7060a03605796360b"
        )

        // 3. AES-ECB Decrypt with PKCS#7 padding
        let ecbKey = "0123456789abcdef"
        let plainText = "{\"ok\":true,\"site\":\"jm\"}"
        let plainBytes = Array(plainText.utf8)
        let padLen = 16 - (plainBytes.count % 16)
        let padded = Data(plainBytes + Array(repeating: UInt8(padLen), count: padLen))
        var encrypted = [UInt8](repeating: 0, count: padded.count + 16)
        var moved = 0
        let keyData = Data(ecbKey.utf8)
        let status = padded.withUnsafeBytes { pPtr in
            keyData.withUnsafeBytes { kPtr in
                CCCrypt(
                    CCOperation(kCCEncrypt),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCOptions(kCCOptionECBMode),
                    kPtr.baseAddress,
                    keyData.count,
                    nil,
                    pPtr.baseAddress,
                    padded.count,
                    &encrypted,
                    encrypted.count,
                    &moved
                )
            }
        }
        XCTAssertEqual(status, CCCryptorStatus(kCCSuccess))
        let b64 = Data(encrypted.prefix(moved)).base64EncodedString()
        let decrypted = try ParkCrypto.aesEcbDecrypt(base64: b64, key: ecbKey)
        XCTAssertEqual(decrypted, plainText)

        // 4. AES-GCM Encrypt & Decrypt with AAD
        let gcmKeyHex = "000102030405060708090a0b0c0d0e0f"
        let gcmIvHex = "aabbccddeeff001122334455"
        let gcmPlainHex = "48656c6c6f5061726b"
        let aadHex = "deadbeef"
        let sealedBytes = try ParkCrypto.execute(
            op: "aesGcmEncrypt",
            args: ["key": gcmKeyHex, "iv": gcmIvHex, "plaintext": gcmPlainHex, "aad": aadHex]
        ) as? [Int]
        XCTAssertNotNil(sealedBytes)
        let cipherHex = (sealedBytes ?? []).map { String(format: "%02x", $0) }.joined()
        let openedBytes = try ParkCrypto.execute(
            op: "aesGcmDecrypt",
            args: ["key": gcmKeyHex, "iv": gcmIvHex, "ciphertext": cipherHex, "aad": aadHex]
        ) as? [Int]
        let openedHex = (openedBytes ?? []).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(openedHex, gcmPlainHex)
    }

    func testGB18030ChineseNovelCharsetDecoding() throws {
        let html = "<html><head><meta charset=\"gb2312\"></head><body><h1>禁忌书屋·第一章 风雪夜归人</h1></body></html>"
        let gbEnc = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
            )
        )
        let gbData = try XCTUnwrap(html.data(using: gbEnc))
        // Ensure raw GBK bytes are NOT valid UTF-8
        XCTAssertNil(String(data: gbData, encoding: .utf8))
        let decoded = ParkNetwork.decodeHTTPText(data: gbData, response: nil)
        XCTAssertTrue(decoded.contains("禁忌书屋·第一章 风雪夜归人"))
    }

    func testJMComicHorizontalStripUnscramblingWithRemainderRows() throws {
        // Height 103, segments 10 -> step = 10, rest = 3 (top band after restore should be red, bottom band blue)
        let width = 20
        let height = 103
        let segments = 10
        let step = height / segments // 10
        let rest = height % segments // 3

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true

        // Build scrambled image where `i = 0` (`step + rest = 13` rows of RED) sits at bottom `fromTopY = 90..<103`,
        // and `i = 9` (`10` rows of BLUE) sits at top `fromTopY = 0..<10`.
        let scrambled = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { ctx in
            UIColor.green.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

            // i = 9 (original bottom) placed at scrambled top 0..<10
            UIColor.blue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: step))

            // i = 0 (original top, height = step + rest = 13) placed at scrambled bottom 90..<103
            UIColor.red.setFill()
            ctx.fill(CGRect(x: 0, y: height - step - rest, width: width, height: step + rest))
        }

        let restored = try ParkImageLoader.unscrambleStrips(scrambled, segments: segments)
        let cg = try XCTUnwrap(restored.cgImage)
        XCTAssertEqual(cg.width, width)
        XCTAssertEqual(cg.height, height)

        let topPixel = sampleRGB(cgImage: cg, x: 5, y: 2)
        let bottomPixel = sampleRGB(cgImage: cg, x: 5, y: height - 2)
        XCTAssertGreaterThan(topPixel.r, 200)
        XCTAssertLessThan(topPixel.b, 50)
        XCTAssertGreaterThan(bottomPixel.b, 200)
        XCTAssertLessThan(bottomPixel.r, 50)
    }

    func testLrcAndSrtSubtitleParsers() {
        let lrc = """
        [00:02.50]欢迎回来
        [01:05.00]闭上眼睛休息一下吧
        """
        let lrcCues = ParkSubtitleParser.parse(lrc)
        XCTAssertEqual(lrcCues.count, 2)
        XCTAssertEqual(lrcCues[0].startTime, 2.5, accuracy: 0.05)
        XCTAssertEqual(lrcCues[0].text, "欢迎回来")
        XCTAssertEqual(lrcCues[1].startTime, 65.0, accuracy: 0.05)

        let srt = """
        1
        00:00:03,200 --> 00:00:06,800
        第一句中文字幕

        2
        00:00:07,000 --> 00:00:10,500
        <i>第二句带标签</i>
        """
        let srtCues = ParkSubtitleParser.parse(srt)
        XCTAssertEqual(srtCues.count, 2)
        XCTAssertEqual(srtCues[0].startTime, 3.2, accuracy: 0.05)
        XCTAssertEqual(srtCues[1].text, "第二句带标签")
    }

    @MainActor
    func testBundledChineseTagTranslatorAndJSRuntimeSetup() async throws {
        let translator = ParkTagTranslator.loadFromBundle()
        let translated = translator.translate(tag: "sole female", namespace: "female", sourceKey: "nhentai")
        XCTAssertNotEqual(translated, "")

        // Verify live WebKit park_runtime.js loads non-tavern novel & comic plugins cleanly
        let catalog = ParkJSRuntime.shared.loadCatalogIndex()
        let cool18Entry = try XCTUnwrap(catalog.first(where: { $0.key == "cool18" }))
        let cool18Manifest = try await ParkJSRuntime.shared.manifest(for: cool18Entry)
        XCTAssertEqual(cool18Manifest.key, "cool18")
        XCTAssertEqual(cool18Manifest.type, "novel")
        XCTAssertTrue(cool18Manifest.capabilities.textChapter)
        XCTAssertTrue(cool18Manifest.capabilities.search)
    }

    private func sampleRGB(cgImage: CGImage, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
        var pixel = [UInt8](repeating: 0, count: 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        if let ctx = CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) {
            ctx.draw(
                cgImage,
                in: CGRect(x: -CGFloat(x), y: -CGFloat(cgImage.height - 1 - y), width: CGFloat(cgImage.width), height: CGFloat(cgImage.height))
            )
        }
        return (pixel[0], pixel[1], pixel[2])
    }
}
