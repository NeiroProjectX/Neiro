import XCTest
@testable import Neiro

final class RJClipboardMatcherTests: XCTestCase {

    func testRejectsBareNumericCodesAndSensitiveText() {
        let rejectedInputs: [String?] = [
            nil,
            "",
            "   \n\t ",
            "123456",
            "1234567",
            "20261128",
            "01254820",
            "您的验证码为 482910，请在5分钟内输入",
            "订单号 2026112801 已发货",
            "PIN: 654321",
            "ARJ123456",
            "RJ123456789",
            "RJ12345",
            "https://www.asmr.one/playlist?id=123456",
            "https://fake-asmr.one/work/123456",
            "https://notasmr.one/work?id=123456"
        ]

        for input in rejectedInputs {
            XCTAssertNil(RJClipboardMatcher.match(input), "Expected nil for input: \(String(describing: input))")
        }
    }

    func testPreservesExplicitPrefixAndDigitLength() {
        let cases: [(input: String, id: Int, code: String)] = [
            ("RJ123456", 123456, "RJ123456"),
            ("rj123456", 123456, "RJ123456"),
            ("RJ01234567", 1234567, "RJ01234567"),
            ("VJ012345", 12345, "VJ012345"),
            ("vj012345", 12345, "VJ012345"),
            ("BJ123456", 123456, "BJ123456"),
            ("推荐收听【VJ012345】今晚必听", 12345, "VJ012345")
        ]

        for item in cases {
            let result = RJClipboardMatcher.match(item.input)
            XCTAssertEqual(result?.id, item.id, "Input: \(item.input)")
            XCTAssertEqual(result?.rjCode, item.code, "Input: \(item.input)")
        }
    }

    func testMatchesDLsiteURLsWithPrefixPreserved() {
        let cases: [(url: String, id: Int, code: String)] = [
            ("https://www.dlsite.com/maniax/work/=/product_id/RJ123456.html", 123456, "RJ123456"),
            ("https://www.dlsite.com/maniax/work/=/product_id/RJ01234567.html", 1234567, "RJ01234567"),
            ("https://www.dlsite.com/pro/work/=/product_id/VJ012345.html", 12345, "VJ012345"),
            ("https://www.dlsite.com/books/work/=/product_id/bj123456.html", 123456, "BJ123456")
        ]

        for item in cases {
            let result = RJClipboardMatcher.match(item.url)
            XCTAssertEqual(result?.id, item.id, "URL: \(item.url)")
            XCTAssertEqual(result?.rjCode, item.code, "URL: \(item.url)")
        }
    }

    func testMatchesAsmrOneAndMirrorWorkURLs() {
        let cases: [(url: String, id: Int, code: String)] = [
            ("https://www.asmr.one/work/RJ123456", 123456, "RJ123456"),
            ("https://asmr.one/work/RJ01234567", 1234567, "RJ01234567"),
            ("https://asmr-100.com/work/VJ012345", 12345, "VJ012345"),
            ("https://asmr-200.com/work/BJ123456", 123456, "BJ123456"),
            ("https://asmr-300.com/work/RJ123456", 123456, "RJ123456"),
            ("https://www.asmr.one/work?id=123456", 123456, "RJ123456"),
            ("https://www.asmr.one/work?id=1254820", 1254820, "RJ01254820"),
            ("https://www.asmr.one/work?id=RJ01254820", 1254820, "RJ01254820"),
            ("https://asmr-100.com/work?id=VJ012345", 12345, "VJ012345"),
            ("https://www.asmr.one/work/123456", 123456, "RJ123456")
        ]

        for item in cases {
            let result = RJClipboardMatcher.match(item.url)
            XCTAssertEqual(result?.id, item.id, "URL: \(item.url)")
            XCTAssertEqual(result?.rjCode, item.code, "URL: \(item.url)")
        }
    }
}
