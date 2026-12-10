import XCTest
@testable import Stockbar

final class KoreanChartParseTests: XCTestCase {

    private func loadFixture(_ name: String) throws -> Data {
        let bundle = Bundle(for: type(of: self))
        guard let url = bundle.url(forResource: name, withExtension: "json") else {
            throw XCTSkip("Fixture \(name).json missing — re-run capture step")
        }
        return try Data(contentsOf: url)
    }

    func test_parseKoreanChartPoints_returns_points_and_preclose() throws {
        let data = try loadFixture("chart_005930_ks")
        let result = try XCTUnwrap(ChartService.parseKoreanChartPoints(data))
        XCTAssertGreaterThan(result.preClose, 0)
        XCTAssertFalse(result.points.isEmpty)
        // x 轴基准：KST 09:00 = index 0；最大 index 389（15:29）
        for p in result.points {
            XCTAssertGreaterThanOrEqual(p.id, 0)
            XCTAssertLessThanOrEqual(p.id, 389)
            XCTAssertGreaterThan(p.price, 0)
        }
    }

    func test_parseKoreanChartPoints_invalid_data() {
        let data = "not json".data(using: .utf8)!
        XCTAssertNil(ChartService.parseKoreanChartPoints(data))
    }

    func test_parseKoreanChartPoints_empty_meta() throws {
        let data = try loadFixture("quote_empty")
        XCTAssertNil(ChartService.parseKoreanChartPoints(data))
    }

    // MARK: - Robinhood 美股 24/5 & 腾讯美股兜底

    private let robinhoodOvernightJSON = """
    {
      "symbol": "AAPL",
      "previous_close_price": "352.27",
      "open_time": "2026-12-10T01:00:00Z",
      "historicals": [
        {"begins_at":"2026-12-09T09:00:00Z","close_price":"353.00","session":"pre","interpolated":false},
        {"begins_at":"2026-12-09T14:30:00Z","close_price":"352.50","session":"reg","interpolated":false},
        {"begins_at":"2026-12-09T21:00:00Z","close_price":"352.20","session":"post","interpolated":false},
        {"begins_at":"2026-12-10T01:00:00Z","close_price":"349.14","session":"overnight","interpolated":false},
        {"begins_at":"2026-12-10T06:35:00Z","close_price":"347.85","session":"overnight","interpolated":false}
      ]
    }
    """

    func test_parseRobinhoodUS_overnightProducesDualCharts() throws {
        let data = robinhoodOvernightJSON.data(using: .utf8)!
        let bundle = try XCTUnwrap(ChartService.parseRobinhoodUS(data, isOvernight: true, prevDayPreClose: 354.05))
        XCTAssertEqual(bundle.primary.layout, .usOvernight)
        XCTAssertEqual(bundle.primary.preClose, 352.27, accuracy: 1e-6)
        XCTAssertEqual(bundle.primary.points.map(\.id), [0, 335])
        XCTAssertEqual(bundle.primary.points.map(\.time), ["20:00", "01:35"])

        let sec = try XCTUnwrap(bundle.secondary)
        XCTAssertEqual(sec.layout, .usStandard)
        XCTAssertEqual(sec.preClose, 354.05, accuracy: 1e-6)
        XCTAssertEqual(sec.points.map(\.id), [0, 330, 720])
    }

    func test_parseRobinhoodUS_overnightAllInterpolated_fallsBackToPreviousDay() throws {
        let otc = robinhoodOvernightJSON.replacingOccurrences(
            of: "\"session\":\"overnight\",\"interpolated\":false",
            with: "\"session\":\"overnight\",\"interpolated\":true"
        )
        let bundle = try XCTUnwrap(ChartService.parseRobinhoodUS(otc.data(using: .utf8)!, isOvernight: true, prevDayPreClose: 354.05))
        XCTAssertEqual(bundle.primary.layout, .usStandard)
        XCTAssertNil(bundle.secondary)
        XCTAssertEqual(bundle.primary.subtitle, "该股暂无夜盘成交")
    }

    func test_parseRobinhoodUS_regularHoursProduces24hFullDay() throws {
        let json = """
        {
          "symbol": "AAPL",
          "previous_close_price": "352.27",
          "historicals": [
            {"begins_at":"2026-12-10T01:00:00Z","close_price":"349.14","session":"overnight","interpolated":false},
            {"begins_at":"2026-12-10T09:00:00Z","close_price":"350.00","session":"pre","interpolated":false},
            {"begins_at":"2026-12-10T14:30:00Z","close_price":"351.20","session":"reg","interpolated":false},
            {"begins_at":"2026-12-10T21:00:00Z","close_price":"353.00","session":"post","interpolated":false}
          ]
        }
        """
        let bundle = try XCTUnwrap(ChartService.parseRobinhoodUS(json.data(using: .utf8)!, isOvernight: false))
        XCTAssertEqual(bundle.primary.layout, .usFullDay)
        XCTAssertEqual(bundle.primary.points.map(\.id), [0, 480, 810, 1200])
        XCTAssertNil(bundle.secondary)
    }

    func test_parseTencentUSMinute_parsesRegularSession() throws {
        let json = #"{"code":0,"data":{"usAAPL":{"data":{"data":["0930 352.44 905883","1600 352.27 31715296"]},"qt":{"usAAPL":["delay","苹果","AAPL.OQ","352.27","354.05"]}}}}"#
        let panel = try XCTUnwrap(ChartService.parseTencentUSMinute(json.data(using: .utf8)!, stockId: "usr_aapl"))
        XCTAssertEqual(panel.layout, .usStandard)
        XCTAssertEqual(panel.preClose, 354.05, accuracy: 1e-6)
        XCTAssertEqual(panel.points.map(\.id), [330, 720])
    }
}
