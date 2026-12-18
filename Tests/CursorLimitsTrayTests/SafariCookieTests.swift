import XCTest
@testable import CursorLimitsTray

final class SafariCookieTests: XCTestCase {
    func testParsesBinaryCookie() throws {
        let expiry = 1_800_000_000.0 - 978_307_200.0
        let domain = Array("qwen.ai".utf8) + [0]
        let name = Array("refresh_token".utf8) + [0]
        let path = Array("/".utf8) + [0]
        let value = Array("abc".utf8) + [0]
        let strings = domain + name + path + value

        var cookie = Data()
        func le32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { cookie.append(contentsOf: $0) } }
        func le64(_ value: UInt64) { withUnsafeBytes(of: value.littleEndian) { cookie.append(contentsOf: $0) } }
        let size = UInt32(56 + strings.count)
        le32(size)
        le32(0)
        le32(1) // secure
        le32(0)
        le32(56)
        le32(56 + UInt32(domain.count))
        le32(56 + UInt32(domain.count + name.count))
        le32(56 + UInt32(domain.count + name.count + path.count))
        le32(0)
        le32(0)
        le64(expiry.bitPattern)
        le64(0)
        cookie.append(contentsOf: strings)

        var page = Data()
        func pageLE32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { page.append(contentsOf: $0) } }
        pageLE32(0x00000100)
        pageLE32(1)
        pageLE32(12)
        page.append(cookie)

        var file = Data("cook".utf8)
        func be32(_ value: UInt32) { withUnsafeBytes(of: value.bigEndian) { file.append(contentsOf: $0) } }
        be32(1)
        be32(UInt32(page.count))
        file.append(page)

        let cookies = try SafariCookieReader.parse(file)
        XCTAssertEqual(cookies.count, 1)
        XCTAssertEqual(cookies[0].name, "refresh_token")
        XCTAssertEqual(cookies[0].value, "abc")
        XCTAssertEqual(cookies[0].domain, "qwen.ai")
        XCTAssertEqual(cookies[0].path, "/")
        XCTAssertTrue(cookies[0].isSecure)
    }

    func testCookieDomainFilterRejectsLookalikes() {
        XCTAssertTrue(SafariCookieReader.cookieDomainMatches("qwen.ai", domain: "qwen.ai"))
        XCTAssertTrue(SafariCookieReader.cookieDomainMatches(".qwen.ai", domain: "qwen.ai"))
        XCTAssertTrue(SafariCookieReader.cookieDomainMatches("chat.qwen.ai", domain: "qwen.ai"))
        XCTAssertFalse(SafariCookieReader.cookieDomainMatches("notqwen.ai", domain: "qwen.ai"))
        XCTAssertFalse(SafariCookieReader.cookieDomainMatches("myqwen.ai", domain: "qwen.ai"))
        XCTAssertFalse(SafariCookieReader.cookieDomainMatches("qwen.ai.evil.example", domain: "qwen.ai"))
    }
}
