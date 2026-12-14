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
        XCTAssertTrue(cool18Manifest.capabilities.feed)
        XCTAssertTrue(cool18Manifest.capabilities.textChapter)
        XCTAssertTrue(cool18Manifest.capabilities.search)
    }

    func testManifestCapabilitiesFeedFallbackAndExplicitFlag() {
        // Missing `capabilities.feed` with non-empty `feeds` falls back to `true`
        let fallbackTrueManifest = ParkSourceManifest(dict: [
            "key": "site_a",
            "name": "Site A",
            "feeds": [["key": "hot", "label": "热门"]],
            "capabilities": ["search": true],
        ])
        XCTAssertTrue(fallbackTrueManifest.capabilities.feed)
        XCTAssertTrue(fallbackTrueManifest.capabilities.search)

        // Missing `capabilities.feed` with empty `feeds` falls back to `false`
        let fallbackFalseManifest = ParkSourceManifest(dict: [
            "key": "site_b",
            "name": "Site B",
            "feeds": [],
            "capabilities": ["reverseSearch": true],
        ])
        XCTAssertFalse(fallbackFalseManifest.capabilities.feed)
        XCTAssertTrue(fallbackFalseManifest.capabilities.reverseSearch)

        // Explicit `capabilities.feed == false` is respected even if `feeds` is non-empty
        let explicitFalseManifest = ParkSourceManifest(dict: [
            "key": "site_c",
            "name": "Site C",
            "feeds": [["key": "hot", "label": "热门"]],
            "capabilities": ["feed": false],
        ])
        XCTAssertFalse(explicitFalseManifest.capabilities.feed)

        // Explicit `capabilities.feed == true` is respected
        let explicitTrueManifest = ParkSourceManifest(dict: [
            "key": "site_d",
            "name": "Site D",
            "feeds": [],
            "capabilities": ["feed": true],
        ])
        XCTAssertTrue(explicitTrueManifest.capabilities.feed)
    }

    @MainActor
    func testHotUpdateDefaultLockPathTraversalAndIntegrityGuards() async throws {
        // 1. Filename whitelist
        XCTAssertTrue(ParkJSRuntime.isValidPluginScriptFileName("cool18.js"))
        XCTAssertTrue(ParkJSRuntime.isValidPluginScriptFileName("catalog-fanza.js"))
        XCTAssertTrue(ParkJSRuntime.isValidPluginScriptFileName("site_v2.1.js"))

        let invalidNames = [
            "",
            ".js",
            ".hidden.js",
            "../evil.js",
            "..\\evil.js",
            "sub/cool18.js",
            "sub\\cool18.js",
            "a..b.js",
            "cool18.json",
            "cool18.js.bak",
            "bad name.js",
        ]
        for bad in invalidNames {
            XCTAssertFalse(ParkJSRuntime.isValidPluginScriptFileName(bad), "Expected invalid filename: \(bad)")
        }

        // 2. Canonical path boundary check inside hotSourcesRoot
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ParkHotRootTest-\(UUID().uuidString)", isDirectory: true)
        let okURL = try ParkJSRuntime.validatedHotSourceFileURL(fileName: "cool18.js", in: root)
        XCTAssertTrue(okURL.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path + "/"))
        XCTAssertEqual(okURL.lastPathComponent, "cool18.js")

        for attack in ["../favorites.json", "../../state/jm.js", "nested/evil.js", "..\\escape.js"] {
            XCTAssertThrowsError(try ParkJSRuntime.validatedHotSourceFileURL(fileName: attack, in: root)) { err in
                let pErr = err as? ParkPluginError
                XCTAssertEqual(pErr?.code, "BLOCKED")
            }
        }

        // 3. SHA-256 script integrity verification
        let sampleScript = Data("Park.register({ key: 'demo' });".utf8)
        let expectedDigest = ParkCrypto.sha256Hex(sampleScript)
        XCTAssertTrue(ParkJSRuntime.verifyScriptIntegrity(sampleScript, expectedSHA256: expectedDigest))
        XCTAssertTrue(ParkJSRuntime.verifyScriptIntegrity(sampleScript, expectedSHA256: expectedDigest.uppercased()))
        XCTAssertFalse(ParkJSRuntime.verifyScriptIntegrity(Data("tampered".utf8), expectedSHA256: expectedDigest))
        XCTAssertFalse(ParkJSRuntime.verifyScriptIntegrity(sampleScript, expectedSHA256: "short"))

        // 4. Default unsigned GitHub hot-update must be blocked unless explicitly confirmed by user
        do {
            _ = try await ParkJSRuntime.shared.hotUpdateSourcesFromGitHub()
            XCTFail("Default hotUpdateSourcesFromGitHub() without explicit user confirmation must fail")
        } catch let pErr as ParkPluginError {
            XCTAssertEqual(pErr.code, "BLOCKED")
        }
    }

    func testNetworkSSRFAndPluginDomainAllowlist() throws {
        let blockedTargets = [
            "http://localhost/admin",
            "https://sub.localhost/api",
            "http://127.0.0.1:8080/health",
            "http://127.1/secret",
            "http://0.0.0.0/",
            "http://10.0.0.1/internal",
            "http://172.16.0.1/internal",
            "http://172.31.255.254/internal",
            "http://192.168.1.1/router",
            "http://169.254.169.254/latest/meta-data/",
            "http://100.64.0.1/tailscale",
            "http://[::1]/loopback",
            "http://[fc00::1]/ula",
            "http://[fd12:3456::1]/ula",
            "http://[fe80::1]/linklocal",
            "http://[::ffff:127.0.0.1]/mapped",
            "http://[::ffff:169.254.169.254]/mapped-meta",
            "http://printer.local/status",
            "http://metadata.google.internal/computeMetadata/v1/",
            "http://router/config",
            "file:///etc/passwd",
            "https://user:pass@example.com/path",
        ]
        for raw in blockedTargets {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertThrowsError(
                try ParkNetworkSecurity.validatePublicURL(url, blockedHosts: ["relay.example.com"]),
                "Expected SSRF/local URL to be blocked: \(raw)"
            ) { err in
                XCTAssertEqual((err as? ParkPluginError)?.code, "BLOCKED")
            }
        }

        // Configured Relay server host must also be blocked even if public
        let relayURL = try XCTUnwrap(URL(string: "https://relay.example.com/api/sessions"))
        XCTAssertThrowsError(
            try ParkNetworkSecurity.validatePublicURL(relayURL, blockedHosts: ["relay.example.com"])
        )

        // Valid public hosts outside private ranges must pass
        XCTAssertNoThrow(try ParkNetworkSecurity.validatePublicURL(try XCTUnwrap(URL(string: "https://video.dmm.co.jp/")), blockedHosts: []))
        XCTAssertNoThrow(try ParkNetworkSecurity.validatePublicURL(try XCTUnwrap(URL(string: "https://172.15.0.1/")), blockedHosts: []))
        XCTAssertNoThrow(try ParkNetworkSecurity.validatePublicURL(try XCTUnwrap(URL(string: "https://172.32.0.1/")), blockedHosts: []))

        // Plugin domain allowlist enforcement
        let dmmAPI = try XCTUnwrap(URL(string: "https://api.dmm.co.jp/graphql"))
        XCTAssertNoThrow(try ParkNetworkSecurity.validatePluginRequestURL(
            dmmAPI,
            method: "POST",
            sourceKey: "catalog-fanza",
            allowedDomains: ["dmm.co.jp"],
            hasCredentialsOrBody: true,
            blockedHosts: ["relay.example.com"]
        ))

        let unauthorizedAPI = try XCTUnwrap(URL(string: "https://evil.example.org/steal"))
        XCTAssertThrowsError(try ParkNetworkSecurity.validatePluginRequestURL(
            unauthorizedAPI,
            method: "POST",
            sourceKey: "catalog-fanza",
            allowedDomains: ["dmm.co.jp"],
            hasCredentialsOrBody: true,
            blockedHosts: ["relay.example.com"]
        ))
        XCTAssertThrowsError(try ParkNetworkSecurity.validatePluginRequestURL(
            unauthorizedAPI,
            method: "GET",
            sourceKey: "catalog-fanza",
            allowedDomains: ["dmm.co.jp"],
            hasCredentialsOrBody: false,
            blockedHosts: ["relay.example.com"]
        ))

        // Cross-domain public image CDN read-only GET (no credentials/body) is allowed
        let publicCDNImage = try XCTUnwrap(URL(string: "https://fourhoi.com/abc/cover.jpg"))
        XCTAssertNoThrow(try ParkNetworkSecurity.validatePluginRequestURL(
            publicCDNImage,
            method: "GET",
            sourceKey: "missav",
            allowedDomains: ["missav.ai"],
            hasCredentialsOrBody: false,
            blockedHosts: ["relay.example.com"]
        ))

        // Cross-domain image GET to private IP or Relay server must still be blocked
        let privateImage = try XCTUnwrap(URL(string: "http://192.168.1.10/cover.jpg"))
        XCTAssertThrowsError(try ParkNetworkSecurity.validatePluginRequestURL(
            privateImage,
            method: "GET",
            sourceKey: "missav",
            allowedDomains: ["missav.ai"],
            hasCredentialsOrBody: false,
            allowCrossDomainPublicMediaRead: true,
            blockedHosts: ["relay.example.com"]
        ))
        let relayImage = try XCTUnwrap(URL(string: "https://relay.example.com/uploads/cover.jpg"))
        XCTAssertThrowsError(try ParkNetworkSecurity.validatePluginRequestURL(
            relayImage,
            method: "GET",
            sourceKey: "missav",
            allowedDomains: ["missav.ai"],
            hasCredentialsOrBody: false,
            allowCrossDomainPublicMediaRead: true,
            blockedHosts: ["relay.example.com"]
        ))
    }

    func testPublicSuffixCookieIsolationAndPerSiteDataStoreIds() throws {
        // Multi-label public suffix eTLD+1 resolution (never collapses to `co.jp` or `com.cn`)
        XCTAssertEqual(ParkDomainPolicy.registrableDomain(for: "video.dmm.co.jp"), "dmm.co.jp")
        XCTAssertEqual(ParkDomainPolicy.registrableDomain(for: "sub.site.com.cn"), "site.com.cn")
        XCTAssertEqual(ParkDomainPolicy.registrableDomain(for: "www.example.com"), "example.com")
        XCTAssertNil(ParkDomainPolicy.registrableDomain(for: "co.jp"))
        XCTAssertNil(ParkDomainPolicy.registrableDomain(for: "com.cn"))
        XCTAssertNil(ParkDomainPolicy.registrableDomain(for: "jp"))

        // Allowed cookie zones from fallback host must not collapse to public suffix
        XCTAssertEqual(
            ParkDomainPolicy.allowedCookieZones(domains: [], fallbackHost: "video.dmm.co.jp"),
            ["dmm.co.jp"]
        )
        // Explicit `source.domains` must NOT be widened by an unrelated fallbackHost
        XCTAssertEqual(
            ParkDomainPolicy.allowedCookieZones(domains: ["dmm.co.jp"], fallbackHost: "evil.co.jp"),
            ["dmm.co.jp"]
        )

        // Cookie matching: `dmm.co.jp` matches its own subdomains, never other `.co.jp` sites or `.co.jp` itself
        let dmmZones = ParkDomainPolicy.allowedCookieZones(domains: ["dmm.co.jp"], fallbackHost: "video.dmm.co.jp")
        XCTAssertTrue(ParkDomainPolicy.cookieDomain(".dmm.co.jp", matchesAllowedZones: dmmZones))
        XCTAssertTrue(ParkDomainPolicy.cookieDomain("video.dmm.co.jp", matchesAllowedZones: dmmZones))
        XCTAssertTrue(ParkDomainPolicy.cookieDomain("accounts.dmm.co.jp", matchesAllowedZones: dmmZones))
        XCTAssertFalse(ParkDomainPolicy.cookieDomain("amazon.co.jp", matchesAllowedZones: dmmZones))
        XCTAssertFalse(ParkDomainPolicy.cookieDomain(".co.jp", matchesAllowedZones: dmmZones))
        XCTAssertFalse(ParkDomainPolicy.cookieDomain("evil-dmm.co.jp", matchesAllowedZones: dmmZones))

        let cnZones = ParkDomainPolicy.allowedCookieZones(domains: [], fallbackHost: "m.demo.com.cn")
        XCTAssertTrue(ParkDomainPolicy.cookieDomain(".demo.com.cn", matchesAllowedZones: cnZones))
        XCTAssertFalse(ParkDomainPolicy.cookieDomain("other.com.cn", matchesAllowedZones: cnZones))
        XCTAssertFalse(ParkDomainPolicy.cookieDomain(".com.cn", matchesAllowedZones: cnZones))

        // Persisted cookie must refuse public-suffix supercookie domains
        let badSuperCookie = ParkPersistedCookie(
            name: "sid",
            value: "leak",
            domain: ".co.jp",
            path: "/",
            isSecure: true,
            expiresAt: nil
        )
        XCTAssertFalse(badSuperCookie.matches(url: try XCTUnwrap(URL(string: "https://video.dmm.co.jp/"))))

        // Deterministic & distinct per-site WKWebsiteDataStore identifiers
        let id1 = ParkNetwork.websiteDataStoreIdentifier(for: "cool18")
        let id2 = ParkNetwork.websiteDataStoreIdentifier(for: "cool18")
        let id3 = ParkNetwork.websiteDataStoreIdentifier(for: "catalog-fanza")
        XCTAssertEqual(id1, id2)
        XCTAssertNotEqual(id1, id3)
    }

    func testParkCryptoStrictPKCS7PaddingBoundaries() throws {
        // Valid 1-byte padding
        let valid1: [UInt8] = Array(repeating: 0x41, count: 15) + [0x01]
        XCTAssertEqual(try ParkCrypto.stripPKCS7Padding(valid1), Array(repeating: 0x41, count: 15))

        // Valid full 16-byte padding block
        let valid16: [UInt8] = Array(repeating: 0x42, count: 16) + Array(repeating: 0x10, count: 16)
        XCTAssertEqual(try ParkCrypto.stripPKCS7Padding(valid16), Array(repeating: 0x42, count: 16))

        // Invalid partial padding (last byte says 0x02, preceding byte is 0x41)
        let invalidPartial: [UInt8] = Array(repeating: 0x41, count: 15) + [0x02]
        XCTAssertThrowsError(try ParkCrypto.stripPKCS7Padding(invalidPartial))

        // Invalid partial multi-byte padding (`0x04` claimed, only 3 bytes of `0x04`)
        let invalidPartial4: [UInt8] = Array(repeating: 0x41, count: 12) + [0x42, 0x04, 0x04, 0x04]
        XCTAssertThrowsError(try ParkCrypto.stripPKCS7Padding(invalidPartial4))

        // Zero-byte trailing block must fail strict PKCS#7 instead of heuristic zero stripping
        let invalidZero: [UInt8] = Array(repeating: 0x41, count: 15) + [0x00]
        XCTAssertThrowsError(try ParkCrypto.stripPKCS7Padding(invalidZero))

        // Out-of-range trailing byte (> 16) such as unpadded JSON `}` (0x7D) must fail
        let invalidUnpadded: [UInt8] = Array("{\"a\":1234567890}".utf8)
        XCTAssertEqual(invalidUnpadded.count, 16)
        XCTAssertThrowsError(try ParkCrypto.stripPKCS7Padding(invalidUnpadded))

        // End-to-end AES-ECB decrypt with unpadded/corrupted padding must throw instead of silently truncating
        let ecbKey = "0123456789abcdef"
        let keyData = Data(ecbKey.utf8)
        let rawBlock = Data(invalidZero)
        var encrypted = [UInt8](repeating: 0, count: 32)
        var moved = 0
        let status = rawBlock.withUnsafeBytes { pPtr in
            keyData.withUnsafeBytes { kPtr in
                CCCrypt(
                    CCOperation(kCCEncrypt),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCOptions(kCCOptionECBMode),
                    kPtr.baseAddress,
                    keyData.count,
                    nil,
                    pPtr.baseAddress,
                    rawBlock.count,
                    &encrypted,
                    encrypted.count,
                    &moved
                )
            }
        }
        XCTAssertEqual(status, CCCryptorStatus(kCCSuccess))
        let badB64 = Data(encrypted.prefix(moved)).base64EncodedString()
        XCTAssertThrowsError(try ParkCrypto.aesEcbDecrypt(base64: badB64, key: ecbKey))
    }

    @MainActor
    func testUpdateSourceSettingsUsesRealParkRuntimeAPI() async throws {
        XCTAssertTrue(ParkJSRuntime.updateSettingsJavaScript.contains("Park.updateSettings("))
        XCTAssertFalse(ParkJSRuntime.updateSettingsJavaScript.contains("Park.__sources"))

        let catalog = ParkJSRuntime.shared.loadCatalogIndex()
        let cool18Entry = try XCTUnwrap(catalog.first(where: { $0.key == "cool18" }))
        _ = try await ParkJSRuntime.shared.manifest(for: cool18Entry)

        let previous = ParkJSRuntime.shared.loadSourceSettings(for: cool18Entry.key)
        let customUA = "RelayParkTestUA/2.0"
        do {
            try await ParkJSRuntime.shared.updateSourceSettings(["siteUserAgent": customUA], for: cool18Entry)
            let reloaded = ParkJSRuntime.shared.loadSourceSettings(for: cool18Entry.key)
            XCTAssertEqual(ParkJSON.string(reloaded["siteUserAgent"]), customUA)
            let effectiveUA = await ParkNetwork.shared.effectiveUserAgent(for: cool18Entry.key)
            XCTAssertEqual(effectiveUA, customUA)
        } catch {
            try? await ParkJSRuntime.shared.updateSourceSettings(previous, for: cool18Entry)
            throw error
        }
        try? await ParkJSRuntime.shared.updateSourceSettings(previous, for: cool18Entry)
    }

    func testReverseImageEncodingMimeTypeMatchesFormat() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        let smallImg = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64), format: format).image { ctx in
            UIColor.systemPink.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
        let pngPayload = try XCTUnwrap(ParkStore.encodeImageUnderLimit(image: smallImg, maxBytes: 1_750_000))
        XCTAssertEqual(pngPayload.mimeType, "image/png")

        // Force JPEG fallback with a very tight byte budget that PNG cannot satisfy
        let tightImg = UIGraphicsImageRenderer(size: CGSize(width: 400, height: 400), format: format).image { ctx in
            for y in stride(from: 0, to: 400, by: 4) {
                for x in stride(from: 0, to: 400, by: 4) {
                    UIColor(
                        red: CGFloat((x * 37 + y * 13) % 255) / 255.0,
                        green: CGFloat((x * 19 + y * 29) % 255) / 255.0,
                        blue: CGFloat((x * 7 + y * 43) % 255) / 255.0,
                        alpha: 1.0
                    ).setFill()
                    ctx.fill(CGRect(x: x, y: y, width: 4, height: 4))
                }
            }
        }
        let jpegPayload = try XCTUnwrap(ParkStore.encodeImageUnderLimit(image: tightImg, maxBytes: 25_000))
        XCTAssertEqual(jpegPayload.mimeType, "image/jpeg")
        // Verify actual JPEG magic header FF D8
        XCTAssertEqual(jpegPayload.data.prefix(2), Data([0xFF, 0xD8]))
    }

    func testParkImageLoaderSharedCacheClearAndQuota() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ParkImageLoaderTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let loader = ParkImageLoader(
            directoryName: "unused",
            customDirectory: tmpDir,
            diskByteLimit: 2 * 1024 * 1024
        )
        let usageBefore = await loader.diskUsageBytes()
        XCTAssertEqual(usageBefore, 0)
        await loader.clearCache()
        let usageAfter = await loader.diskUsageBytes()
        XCTAssertEqual(usageAfter, 0)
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
