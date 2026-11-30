import Foundation
import XCTest
@testable import Neiro

final class APINumericBoundsTests: XCTestCase {
    func testWorkDurationRejectsUnrepresentableNegativeAndWrongTypeValues() {
        for value in ["1e100", "1.7976931348623157e308", "-1", String(Int.max), "true", #""invalid""#] {
            XCTAssertThrowsError(try decode(Work.self, #"{"id":1,"title":"work","duration":\#(value)}"#)) {
                XCTAssertTrue($0 is DecodingError, "\(value) 应返回解码错误")
            }
        }
    }

    func testDurationPreservesMissingNullAndFractionalCompatibility() throws {
        XCTAssertNil(try decode(Work.self, #"{"id":1,"title":"work"}"#).duration)
        XCTAssertNil(try decode(Work.self, #"{"id":1,"title":"work","duration":null}"#).duration)
        XCTAssertEqual(try decode(Work.self, #"{"id":1,"title":"work","duration":0}"#).duration, 0)
        XCTAssertEqual(try decode(Work.self, #"{"id":1,"title":"work","duration":123.75}"#).duration, 123)
        let limit = APINumericBounds.maximumSeconds
        let work = try decode(Work.self, #"{"id":1,"title":"work","duration":\#(limit)}"#)
        XCTAssertEqual(work.duration, Int(exactly: limit))
    }

    func testRatingAndRatioRejectOutOfDomainNumbers() throws {
        for value in ["1e100", "-0.01", "5.01"] {
            XCTAssertThrowsError(try decode(Work.self, #"{"id":1,"title":"work","rate_average_2dp":\#(value)}"#))
        }
        for value in ["1e100", "-1", "100.01"] {
            XCTAssertThrowsError(try decode(RatingDetail.self, #"{"review_point":5,"count":10,"ratio":\#(value)}"#))
            XCTAssertThrowsError(try decode(Work.self, #"{"id":1,"title":"work","rate_count_detail":[{"review_point":5,"count":10,"ratio":\#(value)}]}"#),
                "父模型不能吞掉危险的嵌套评分数值")
        }
        let detail = try decode(RatingDetail.self, #"{"review_point":5,"count":10,"ratio":42.9}"#)
        XCTAssertEqual(detail.ratio, 42)
        let work = try decode(Work.self, #"{"id":1,"title":"work","rate_average_2dp":4.75}"#)
        XCTAssertEqual(work.rateAverage2dp, 4.75)
    }

    func testTrackDurationRejectsHugeValuesIncludingNestedChildren() throws {
        for value in ["1e100", "-1", String(Int.max)] {
            XCTAssertThrowsError(try decode(TrackNode.self, #"{"type":"audio","title":"a.wav","duration":\#(value)}"#))
            XCTAssertThrowsError(try decode(TrackNode.self, #"{"type":"folder","children":[{"type":"audio","duration":\#(value)}]}"#))
        }
        XCTAssertEqual(try decode(TrackNode.self, #"{"type":"audio","duration":12.75}"#).duration, 12.75)
        XCTAssertNil(try decode(TrackNode.self, #"{"type":"folder","children":[]}"#).duration)
    }

    func testNonFiniteValuesAreRejectedEvenWhenDecoderAllowsTheirStringEncoding() {
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN")
        for value in ["Infinity", "-Infinity", "NaN"] {
            let data = Data(#"{"type":"audio","duration":"\#(value)"}"#.utf8)
            XCTAssertThrowsError(try decoder.decode(TrackNode.self, from: data))
        }
    }

    func testPaginationRejectsZeroNegativeFractionalAndOverflowControls() {
        for json in [
            #"{"currentPage":0,"pageSize":20,"totalCount":1}"#,
            #"{"currentPage":-1,"pageSize":20,"totalCount":1}"#,
            #"{"currentPage":1,"pageSize":0,"totalCount":1}"#,
            #"{"currentPage":1,"pageSize":-1,"totalCount":1}"#,
            #"{"currentPage":1,"pageSize":20,"totalCount":-1}"#,
            #"{"currentPage":1.5,"pageSize":20,"totalCount":1}"#,
            #"{"currentPage":1,"pageSize":1e100,"totalCount":1}"#
        ] {
            XCTAssertThrowsError(try decode(Pagination.self, json))
            XCTAssertThrowsError(try decode(PlaylistPagination.self, json))
        }
        XCTAssertThrowsError(try decode(PlaylistPagination.self, #"{"page":0,"currentPage":1,"pageSize":20,"totalCount":1}"#),
            "非法优先字段 page 不能被 currentPage 掩盖")
    }

    func testPaginationArithmeticHandlesIntMaxWithoutAdditionOrMultiplicationOverflow() throws {
        let full = try decode(Pagination.self, #"{"currentPage":\#(Int.max),"pageSize":1,"totalCount":\#(Int.max)}"#)
        XCTAssertEqual(full.totalPages, Int.max)
        XCTAssertFalse(full.hasNextPage)
        XCTAssertEqual(Pagination.pageCount(totalCount: Int.max, pageSize: 2), Int.max / 2 + 1)
        XCTAssertEqual(Pagination.pageCount(totalCount: Int.max, pageSize: Int.max), 1)
        let hugePage = try decode(Pagination.self, #"{"currentPage":\#(Int.max),"pageSize":\#(Int.max),"totalCount":\#(Int.max)}"#)
        XCTAssertFalse(hugePage.hasNextPage)
        let playlist = try decode(PlaylistPagination.self, #"{"page":1,"pageSize":2,"totalCount":\#(Int.max)}"#)
        XCTAssertEqual(playlist.totalPages, Int.max / 2 + 1)
        XCTAssertTrue(playlist.hasNextPage)
    }

    func testPaginationKeepsEmptyAndPlaylistAliasCompatibility() throws {
        let empty = try decode(Pagination.self, #"{"currentPage":1,"pageSize":20,"totalCount":0}"#)
        XCTAssertEqual(empty.totalPages, 1)
        XCTAssertFalse(empty.hasNextPage)
        let alias = try decode(PlaylistPagination.self, #"{"page":2,"pageSize":20,"totalCount":41}"#)
        let standard = try decode(PlaylistPagination.self, #"{"currentPage":2,"pageSize":20,"totalCount":41}"#)
        XCTAssertEqual(alias, standard)
        XCTAssertEqual(alias.totalPages, 3)
        XCTAssertTrue(alias.hasNextPage)
        XCTAssertEqual(try decode(PlaylistPagination.self, "{}"), PlaylistPagination(currentPage: 1, pageSize: 20, totalCount: 0))
    }

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }
}
