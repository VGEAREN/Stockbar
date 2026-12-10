import Foundation

struct MinutePoint: Identifiable, Equatable {
    let id: Int       // 分钟偏移量（用作 x 轴坐标）
    let time: String  // "09:30"
    let price: Double
}

enum ChartLayout: Equatable {
    case aStock       // 09:30–15:00（0...239）
    case hkStock      // 09:30–16:00（0...329）
    case krStock      // 09:00–15:30（0...389）
    case usStandard   // 04:00–20:00 ET（0...959）：盘前 / 盘中 / 盘后
    case usFullDay    // 20:00–次日20:00 ET（0...1439）：夜盘 / 盘前 / 盘中 / 盘后
    case usOvernight  // 20:00–04:00 ET（0...479）：夜盘实时

    static func defaultFor(_ market: Market) -> ChartLayout {
        switch market {
        case .aStock:  return .aStock
        case .hkStock: return .hkStock
        case .usStock: return .usStandard
        case .krStock: return .krStock
        }
    }
}

struct ChartPanel {
    let points: [MinutePoint]
    let preClose: Double
    let layout: ChartLayout
    var title: String? = nil
    var subtitle: String? = nil
}

struct IntradayChartBundle {
    let primary: ChartPanel
    let secondary: ChartPanel?
}

final class ChartService {

    /// 获取当日分时数据（美股夜盘时段同时返回今日夜盘实时 + 上一交易日）
    static func fetchIntradayChart(stock: Stock, quote: Quote? = nil, now: Date = Date()) async throws -> IntradayChartBundle {
        if stock.market == .usStock {
            return try await fetchUSIntradayBundle(stockId: stock.id, quote: quote, now: now)
        }
        if stock.market == .krStock {
            let (pts, pc) = try await fetchKoreanIntraday(stockId: stock.id)
            return IntradayChartBundle(primary: ChartPanel(points: pts, preClose: pc, layout: .krStock), secondary: nil)
        }
        let (pts, pc) = try await fetchTencentIntraday(stock: stock)
        return IntradayChartBundle(primary: ChartPanel(points: pts, preClose: pc, layout: .defaultFor(stock.market)), secondary: nil)
    }

    /// 兼容旧调用
    static func fetchIntraday(stock: Stock) async throws -> (points: [MinutePoint], preClose: Double) {
        let bundle = try await fetchIntradayChart(stock: stock)
        return (bundle.primary.points, bundle.primary.preClose)
    }

    // MARK: - 腾讯 API（A股 / 港股）

    private static func fetchTencentIntraday(stock: Stock) async throws -> (points: [MinutePoint], preClose: Double) {
        let code = stock.id
        let urlStr = "https://web.ifzq.gtimg.cn/appstock/app/minute/query?_var=min_data_\(code)&code=\(code)"
        guard let url = URL(string: urlStr) else { throw URLError(.badURL) }

        let (data, _) = try await URLSession.shared.data(from: url)
        let body = String(data: data, encoding: .utf8) ?? ""

        guard let eqIdx = body.firstIndex(of: "=") else { throw URLError(.cannotParseResponse) }
        let jsonStr = String(body[body.index(after: eqIdx)...])
            .trimmingCharacters(in: CharacterSet(charactersIn: ";\n "))

        guard let jsonData = jsonStr.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let dataObj = root["data"] as? [String: Any],
              let stockData = dataObj[code] as? [String: Any],
              let innerData = stockData["data"] as? [String: Any],
              let lines = innerData["data"] as? [String]
        else { throw URLError(.cannotParseResponse) }

        var preClose = Double((innerData["preclose"] as? String) ?? "0") ?? 0
        if preClose <= 0,
           let qtObj = stockData["qt"] as? [String: Any],
           let qtArr = qtObj[code] as? [Any],
           qtArr.count > 4,
           let s = qtArr[4] as? String,
           let v = Double(s), v > 0 {
            preClose = v
        }

        var points: [MinutePoint] = []
        for (i, line) in lines.enumerated() {
            let parts = line.components(separatedBy: " ")
            guard parts.count >= 2,
                  let price = Double(parts[1]), price > 0 else { continue }
            let rawTime = parts[0]
            let hhmm = rawTime.count == 4 ? "\(rawTime.prefix(2)):\(rawTime.suffix(2))" : rawTime
            points.append(MinutePoint(id: i, time: hhmm, price: price))
        }

        guard !points.isEmpty else { throw URLError(.cannotParseResponse) }
        return (points, preClose)
    }

    // MARK: - 美股分时三级兜底：Robinhood 24/5 → Yahoo Finance → 腾讯美股分时

    private static func fetchUSIntradayBundle(stockId: String, quote: Quote?, now: Date) async throws -> IntradayChartBundle {
        let isOvernight = AppState.usMarketSession(at: now) == "夜盘"
        let prevDayPreClose = (quote?.previousClose ?? 0) > 0 ? quote?.previousClose : nil

        if let rh = await fetchRobinhoodUS(stockId: stockId, isOvernight: isOvernight, prevDayPreClose: prevDayPreClose) {
            return rh
        }
        if let (pts, pc) = try? await fetchYahooUSIntraday(stockId: stockId) {
            return IntradayChartBundle(primary: ChartPanel(points: pts, preClose: pc, layout: .usStandard), secondary: nil)
        }
        if let tc = await fetchTencentUSIntraday(stockId: stockId) {
            return IntradayChartBundle(primary: tc, secondary: nil)
        }
        throw URLError(.cannotParseResponse)
    }

    private static func usSymbol(for stockId: String) -> String {
        stockId.replacingOccurrences(of: "usr_", with: "").uppercased()
    }

    private static func fetchRobinhoodUS(stockId: String, isOvernight: Bool, prevDayPreClose: Double?) async -> IntradayChartBundle? {
        let sym = usSymbol(for: stockId)
        guard let encoded = sym.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://api.robinhood.com/marketdata/historicals/\(encoded)/?interval=5minute&span=day&bounds=24_5") else {
            return nil
        }
        let req = URLRequest(url: url, timeoutInterval: 8)
        guard let (data, _) = try? await URLSession.shared.data(for: req) else { return nil }
        return parseRobinhoodUS(data, isOvernight: isOvernight, prevDayPreClose: prevDayPreClose)
    }

    private static func fetchTencentUSIntraday(stockId: String) async -> ChartPanel? {
        let sym = usSymbol(for: stockId)
        guard let encoded = sym.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://web.ifzq.gtimg.cn/appstock/app/UsMinute/query?code=us\(encoded)") else {
            return nil
        }
        let req = URLRequest(url: url, timeoutInterval: 8)
        guard let (data, _) = try? await URLSession.shared.data(for: req) else { return nil }
        return parseTencentUSMinute(data, stockId: stockId)
    }

    /// 解析 Robinhood historicals（bounds=24_5，抽出供单元测试使用）：
    /// - 夜盘时段：同时生成「今日夜盘实时（20:00–04:00）」+ secondary「上一交易日（04:00–20:00）」
    /// - 非夜盘时段：有真实夜盘成交时生成 24h 全天（夜盘→盘前→盘中→盘后），否则标准 04:00–20:00
    static func parseRobinhoodUS(_ data: Data, isOvernight: Bool, prevDayPreClose: Double? = nil) -> IntradayChartBundle? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let historicals = root["historicals"] as? [[String: Any]] else { return nil }

        let rhPreClose = (root["previous_close_price"] as? String).flatMap(Double.init).flatMap { $0 > 0 ? $0 : nil } ?? 0

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/New_York")!
        let iso = ISO8601DateFormatter()

        struct RhBar {
            let date: Date
            let year: Int
            let month: Int
            let day: Int
            let hour: Int
            let minute: Int
            let price: Double
            let session: String
            let interpolated: Bool

            var dateKey: Int { year * 10000 + month * 100 + day }
            var hhmm: String { String(format: "%02d:%02d", hour, minute) }
            var minuteFrom2000: Int { hour >= 20 ? (hour - 20) * 60 + minute : (hour + 4) * 60 + minute }
            var minuteFrom0400: Int { (hour - 4) * 60 + minute }
        }

        var bars: [RhBar] = []
        bars.reserveCapacity(historicals.count)
        for item in historicals {
            guard let beginsAt = item["begins_at"] as? String,
                  let closeStr = item["close_price"] as? String,
                  let price = Double(closeStr), price > 0,
                  let session = item["session"] as? String else { continue }
            let trimmed = beginsAt.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
            guard let date = iso.date(from: trimmed) else { continue }
            let comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: date)
            let interpolated = (item["interpolated"] as? Bool) ?? false
            bars.append(RhBar(
                date: date,
                year: comps.year ?? 0,
                month: comps.month ?? 0,
                day: comps.day ?? 0,
                hour: comps.hour ?? 0,
                minute: comps.minute ?? 0,
                price: price,
                session: session,
                interpolated: interpolated
            ))
        }
        guard !bars.isEmpty else { return nil }
        bars.sort { $0.date < $1.date }

        let latest = bars.last!
        let currentDayStart: Date = {
            let day20 = cal.date(bySettingHour: 20, minute: 0, second: 0, of: latest.date) ?? latest.date
            return latest.hour >= 20 ? day20 : (cal.date(byAdding: .day, value: -1, to: day20) ?? day20)
        }()

        if isOvernight {
            let tonightBars = bars.filter { $0.date >= currentDayStart && $0.session == "overnight" }
            let hasRealOvernight = tonightBars.contains { !$0.interpolated }
            let overnightPoints: [MinutePoint] = hasRealOvernight ? tonightBars.compactMap { b in
                let idx = b.minuteFrom2000
                guard idx >= 0, idx <= 479 else { return nil }
                return MinutePoint(id: idx, time: b.hhmm, price: b.price)
            } : []

            let prevCandidates = bars.filter {
                $0.date < currentDayStart && ($0.session == "pre" || $0.session == "reg" || $0.session == "post")
            }
            let prevDateKey = prevCandidates.map(\.dateKey).max()
            let prevPoints: [MinutePoint] = prevCandidates.filter { $0.dateKey == prevDateKey }.compactMap { b in
                let idx = b.minuteFrom0400
                guard idx >= 0, idx <= 959 else { return nil }
                return MinutePoint(id: idx, time: b.hhmm, price: b.price)
            }
            let prevPanel: ChartPanel? = prevPoints.isEmpty ? nil : ChartPanel(
                points: prevPoints,
                preClose: (prevDayPreClose ?? 0) > 0 ? prevDayPreClose! : prevPoints[0].price,
                layout: .usStandard,
                title: "上一交易日",
                subtitle: "ET 04:00–20:00"
            )

            if !overnightPoints.isEmpty {
                let primary = ChartPanel(
                    points: overnightPoints,
                    preClose: rhPreClose,
                    layout: .usOvernight,
                    title: "今日夜盘（实时）",
                    subtitle: "ET 20:00–04:00"
                )
                return IntradayChartBundle(primary: primary, secondary: prevPanel)
            } else if var prev = prevPanel {
                prev.subtitle = "该股暂无夜盘成交"
                return IntradayChartBundle(primary: prev, secondary: nil)
            }
            return nil
        }

        let dayBars = bars.filter { $0.date >= currentDayStart }
        let hasRealOvernight = dayBars.contains { $0.session == "overnight" && !$0.interpolated }
        if hasRealOvernight {
            let pts: [MinutePoint] = dayBars.compactMap { b in
                let idx = b.minuteFrom2000
                guard idx >= 0, idx <= 1439 else { return nil }
                return MinutePoint(id: idx, time: b.hhmm, price: b.price)
            }
            if !pts.isEmpty {
                return IntradayChartBundle(
                    primary: ChartPanel(points: pts, preClose: rhPreClose, layout: .usFullDay,
                                        title: "当日 24 小时", subtitle: "夜盘 · 盘前 · 盘中 · 盘后"),
                    secondary: nil
                )
            }
        }
        let stdPts: [MinutePoint] = dayBars.filter { $0.session != "overnight" }.compactMap { b in
            let idx = b.minuteFrom0400
            guard idx >= 0, idx <= 959 else { return nil }
            return MinutePoint(id: idx, time: b.hhmm, price: b.price)
        }
        guard !stdPts.isEmpty else { return nil }
        return IntradayChartBundle(primary: ChartPanel(points: stdPts, preClose: rhPreClose, layout: .usStandard), secondary: nil)
    }

    /// 解析腾讯美股分时（国内直连兜底，正盘 09:30–16:00 映射到 US_STANDARD 330...720）
    static func parseTencentUSMinute(_ data: Data, stockId: String) -> ChartPanel? {
        let key = "us\(usSymbol(for: stockId))"
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataObj = root["data"] as? [String: Any],
              let stockData = dataObj[key] as? [String: Any],
              let inner = stockData["data"] as? [String: Any],
              let lines = inner["data"] as? [String] else { return nil }

        var preClose: Double = 0
        if let qtObj = stockData["qt"] as? [String: Any],
           let qtArr = qtObj[key] as? [Any],
           qtArr.count > 4,
           let s = qtArr[4] as? String,
           let v = Double(s), v > 0 {
            preClose = v
        }

        var byIdx: [Int: MinutePoint] = [:]
        for line in lines {
            let parts = line.components(separatedBy: " ")
            guard parts.count >= 2, parts[0].count == 4,
                  let h = Int(parts[0].prefix(2)),
                  let m = Int(parts[0].suffix(2)),
                  let price = Double(parts[1]), price > 0 else { continue }
            let idx = (h * 60 + m) - 4 * 60
            guard idx >= 0, idx <= 959 else { continue }
            byIdx[idx] = MinutePoint(id: idx, time: "\(parts[0].prefix(2)):\(parts[0].suffix(2))", price: price)
        }
        let points = byIdx.keys.sorted().compactMap { byIdx[$0] }
        guard !points.isEmpty else { return nil }
        return ChartPanel(points: points, preClose: preClose, layout: .usStandard, subtitle: "仅正盘（备用源）")
    }

    // MARK: - Yahoo Finance API（美股，盘前→盘中→盘后，04:00-20:00 ET）
    // x 轴以 04:00 ET 为 index=0，最大 index=959

    private static func fetchYahooUSIntraday(stockId: String) async throws -> (points: [MinutePoint], preClose: Double) {
        let ticker = stockId
            .replacingOccurrences(of: "usr_", with: "")
            .replacingOccurrences(of: "$", with: "-")
            .replacingOccurrences(of: ".", with: "-")
            .uppercased()

        let urlStr = "https://query1.finance.yahoo.com/v8/finance/chart/\(ticker)?interval=1m&range=1d&includePrePost=true"
        guard let url = URL(string: urlStr) else { throw URLError(.badURL) }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")

        let (data, _) = try await URLSession.shared.data(for: request)

        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let chart = root["chart"] as? [String: Any],
              let results = chart["result"] as? [[String: Any]],
              let result = results.first else { throw URLError(.cannotParseResponse) }

        let meta = result["meta"] as? [String: Any] ?? [:]
        let preClose = (meta["chartPreviousClose"] as? Double)
                    ?? (meta["previousClose"] as? Double)
                    ?? 0

        guard let timestamps = result["timestamp"] as? [Double],
              let indicators = result["indicators"] as? [String: Any],
              let quoteArr = indicators["quote"] as? [[String: Any]],
              let rawCloses = quoteArr.first?["close"] as? [Any]
        else { throw URLError(.cannotParseResponse) }

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/New_York")!
        let fmt = DateFormatter()
        fmt.timeZone = cal.timeZone
        fmt.dateFormat = "HH:mm"

        var points: [MinutePoint] = []
        for (i, ts) in timestamps.enumerated() {
            guard i < rawCloses.count,
                  let price = rawCloses[i] as? Double, price > 0 else { continue }
            let date = Date(timeIntervalSince1970: ts)
            let comps = cal.dateComponents([.hour, .minute], from: date)
            let minuteOfDay = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
            let idx = minuteOfDay - (4 * 60)   // 距 04:00 的分钟数
            guard idx >= 0, idx <= 959 else { continue }
            points.append(MinutePoint(id: idx, time: fmt.string(from: date), price: price))
        }

        guard !points.isEmpty else { throw URLError(.cannotParseResponse) }
        return (points, preClose)
    }

    // MARK: - Yahoo Finance API（韩股，KST 09:00-15:30）
    // x 轴以 09:00 KST 为 index=0，最大 index=389（15:29）

    private static func fetchKoreanIntraday(stockId: String) async throws -> (points: [MinutePoint], preClose: Double) {
        guard let symbol = KoreanStockID.toYahooSymbol(stockId) else {
            throw URLError(.badURL)
        }
        let urlStr = "https://query1.finance.yahoo.com/v8/finance/chart/\(symbol)?interval=1m&range=1d"
        guard let url = URL(string: urlStr) else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")

        let (data, _) = try await URLSession.shared.data(for: request)
        guard let result = parseKoreanChartPoints(data) else { throw URLError(.cannotParseResponse) }
        return result
    }

    /// 解析 Yahoo v8 chart 响应为韩股 MinutePoint 列表 + 昨收。
    /// 抽出供单元测试使用；失败返回 nil。
    static func parseKoreanChartPoints(_ data: Data) -> (points: [MinutePoint], preClose: Double)? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let chart = root["chart"] as? [String: Any],
              let results = chart["result"] as? [[String: Any]],
              let result = results.first else { return nil }

        let meta = result["meta"] as? [String: Any] ?? [:]
        let preClose = (meta["chartPreviousClose"] as? Double)
                    ?? (meta["previousClose"] as? Double)
                    ?? 0
        guard let timestamps = result["timestamp"] as? [Double],
              let indicators = result["indicators"] as? [String: Any],
              let quoteArr = indicators["quote"] as? [[String: Any]],
              let rawCloses = quoteArr.first?["close"] as? [Any] else { return nil }

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Seoul")!
        let fmt = DateFormatter()
        fmt.timeZone = cal.timeZone
        fmt.dateFormat = "HH:mm"

        var points: [MinutePoint] = []
        for (i, ts) in timestamps.enumerated() {
            guard i < rawCloses.count,
                  let price = rawCloses[i] as? Double, price > 0 else { continue }
            let date = Date(timeIntervalSince1970: ts)
            let comps = cal.dateComponents([.hour, .minute], from: date)
            let minuteOfDay = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
            let idx = minuteOfDay - (9 * 60)  // 距 09:00 的分钟数
            guard idx >= 0, idx <= 389 else { continue }
            points.append(MinutePoint(id: idx, time: fmt.string(from: date), price: price))
        }
        guard !points.isEmpty else { return nil }
        return (points, preClose)
    }
}
