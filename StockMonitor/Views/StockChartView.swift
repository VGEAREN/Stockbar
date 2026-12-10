import SwiftUI
import Charts

struct StockChartView: View {
    let stock: Stock
    let onClose: () -> Void
    @EnvironmentObject var appState: AppState

    @State private var bundle: IntradayChartBundle? = nil
    @State private var isLoading = true
    @State private var loadFailed = false

    private var quote: Quote? { appState.quotes[stock.id] }

    var body: some View {
        VStack(spacing: 0) {
            headerView
            Divider()
            contentView
        }
        .task { await load() }
    }

    // MARK: - 顶部信息栏

    private var headerView: some View {
        HStack(alignment: .center, spacing: 6) {
            Button(action: onClose) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 1) {
                Text(stock.name)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Text(stock.id)
                    .font(.system(size: 9))
                    .foregroundColor(.secondary)
            }

            Spacer()

            if let q = quote {
                VStack(alignment: .trailing, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(q.formattedPrice)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(appState.quoteColor(for: q))
                        Text(q.formattedPercent)
                            .font(.system(size: 10))
                            .foregroundColor(appState.quoteColor(for: q))
                    }
                    if stock.market == .usStock,
                       let extPrice = q.formattedExtendedPrice,
                       let extPct = q.formattedExtendedPercent {
                        Text("\(AppState.usExtendedPriceLabel()) \(extPrice)  \(extPct)")
                            .font(.system(size: 9))
                            .foregroundColor(
                                (q.extendedChangePercent ?? 0) >= 0
                                    ? Color(appState.config.upColorName)
                                    : Color(appState.config.downColorName)
                            )
                    }
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    // MARK: - 内容区（单图或美股夜盘双图）

    @ViewBuilder
    private var contentView: some View {
        if isLoading {
            ProgressView()
                .frame(maxWidth: .infinity)
                .frame(height: 200)
        } else if loadFailed || bundle == nil || bundle?.primary.points.isEmpty == true {
            Text("暂无分时数据")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity)
                .frame(height: 200)
        } else if let b = bundle {
            let dual = b.secondary != nil && !(b.secondary!.points.isEmpty)
            let chartHeight: CGFloat = dual ? 135 : 195
            VStack(spacing: 0) {
                ChartPanelView(
                    panel: b.primary,
                    preClose: resolvePreClose(b.primary, isSecondary: false),
                    latestPrice: resolveLatestPrice(b.primary, isSecondary: false),
                    preCloseLabel: "昨收",
                    openLabel: b.primary.layout == .usOvernight ? "开盘" : "今开",
                    latestLabel: b.primary.layout == .usOvernight ? "最新" : "现价",
                    chartHeight: chartHeight
                )
                if dual, let sec = b.secondary {
                    Divider()
                        .padding(.vertical, 2)
                    ChartPanelView(
                        panel: sec,
                        preClose: resolvePreClose(sec, isSecondary: true),
                        latestPrice: resolveLatestPrice(sec, isSecondary: true),
                        preCloseLabel: "前收",
                        openLabel: "开盘",
                        latestLabel: "收盘",
                        chartHeight: chartHeight
                    )
                }
            }
        }
    }

    private func resolvePreClose(_ panel: ChartPanel, isSecondary: Bool) -> Double {
        if panel.preClose > 0 { return panel.preClose }
        if !isSecondary && panel.layout == .usOvernight {
            return (quote?.price ?? 0) > 0 ? quote!.price : (panel.points.first?.price ?? 0)
        }
        return (quote?.previousClose ?? 0) > 0 ? quote!.previousClose : (panel.points.first?.price ?? 0)
    }

    private func resolveLatestPrice(_ panel: ChartPanel, isSecondary: Bool) -> Double {
        let lastPoint = panel.points.last?.price ?? 0
        if isSecondary { return quote?.price ?? lastPoint }
        switch panel.layout {
        case .usOvernight:
            return quote?.extendedPrice ?? lastPoint
        case .usFullDay:
            if AppState.usMarketSession() == "盘中" {
                return quote?.price ?? lastPoint
            }
            return quote?.extendedPrice ?? quote?.price ?? lastPoint
        default:
            return quote?.price ?? lastPoint
        }
    }

    // MARK: - 数据加载

    private func load() async {
        isLoading = true
        loadFailed = false
        do {
            self.bundle = try await ChartService.fetchIntradayChart(stock: stock, quote: quote)
        } catch {
            loadFailed = true
        }
        isLoading = false
    }
}

// MARK: - 单个分时图面板（支持悬停 / 拖动查看时间、价格与涨跌幅）

private struct ChartPanelView: View {
    let panel: ChartPanel
    let preClose: Double
    let latestPrice: Double
    let preCloseLabel: String
    let openLabel: String
    let latestLabel: String
    let chartHeight: CGFloat

    @EnvironmentObject var appState: AppState
    @State private var selectedPoint: MinutePoint? = nil

    private var fullDayRange: ClosedRange<Int> {
        let maxPoint = panel.points.map(\.id).max() ?? 0
        let base: Int
        switch panel.layout {
        case .aStock:      base = 239
        case .hkStock:     base = 329
        case .krStock:     base = 389
        case .usStandard:  base = 959
        case .usFullDay:   base = 1439
        case .usOvernight: base = 479
        }
        return 0...max(base, maxPoint)
    }

    private var xAxisLabels: [(Int, String)] {
        switch panel.layout {
        case .aStock:
            return [(0, "09:30"), (60, "10:30"), (120, "13:00"), (180, "14:00"), (239, "15:00")]
        case .hkStock:
            return [(0, "09:30"), (75, "10:45"), (150, "13:00"), (240, "15:00"), (329, "16:00")]
        case .krStock:
            return [(0, "09:00"), (90, "10:30"), (180, "12:00"), (270, "13:30"), (389, "15:30")]
        case .usStandard:
            return [(0, "04:00"), (330, "09:30"), (570, "13:30"), (720, "16:00"), (959, "20:00")]
        case .usFullDay:
            return [(0, "20:00"), (480, "04:00"), (810, "09:30"), (1200, "16:00"), (1439, "20:00")]
        case .usOvernight:
            return [(0, "20:00"), (120, "22:00"), (240, "00:00"), (360, "02:00"), (479, "04:00")]
        }
    }

    private var sessionBands: [(name: String, start: Int, end: Int, color: Color)] {
        switch panel.layout {
        case .usStandard:
            return [
                ("盘前", 0,   329, Color.indigo),
                ("盘中", 330, 719, Color.teal),
                ("盘后", 720, 959, Color.orange),
            ]
        case .usFullDay:
            return [
                ("夜盘", 0,    479,  Color.purple),
                ("盘前", 480,  809,  Color.indigo),
                ("盘中", 810,  1199, Color.teal),
                ("盘后", 1200, 1439, Color.orange),
            ]
        case .usOvernight:
            return [
                ("夜盘", 0, 479, Color.purple),
            ]
        default:
            return []
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            sectionHeader
            lineChart
                .frame(height: chartHeight)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
            statsRow
        }
    }

    private var sectionHeader: some View {
        HStack(spacing: 6) {
            Text(panel.title ?? "分时走势")
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.primary)
            Spacer()
            if let sp = selectedPoint {
                let pct = preClose > 0 ? (sp.price - preClose) / preClose * 100 : 0
                let sign = pct >= 0 ? "+" : ""
                let color: Color = pct >= 0
                    ? Color(appState.config.upColorName)
                    : Color(appState.config.downColorName)
                HStack(spacing: 4) {
                    Text(sp.time)
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                    Text(fmt(sp.price))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(color)
                    Text(String(format: "%@%.2f%%", sign, pct))
                        .font(.system(size: 9, weight: .medium))
                        .foregroundColor(color)
                }
            } else {
                Text(panel.subtitle ?? "悬停查看价格")
                    .font(.system(size: 9))
                    .foregroundColor(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 4)
        .padding(.bottom, 1)
    }

    private var lineChart: some View {
        let points = panel.points
        let prices = points.map(\.price)
        let minP = prices.min() ?? preClose
        let maxP = prices.max() ?? preClose
        let maxDev = max(abs(maxP - preClose), abs(preClose - minP), preClose * 0.005)
        let yMin = preClose - maxDev * 1.15
        let yMax = preClose + maxDev * 1.15

        let lastPrice = prices.last ?? preClose
        let lineColor: Color = lastPrice >= preClose
            ? Color(appState.config.upColorName)
            : Color(appState.config.downColorName)

        let labelPositions = xAxisLabels.map(\.0)
        let bands = sessionBands
        let labelY = yMin + (yMax - yMin) * 0.88

        return Chart {
            ForEach(bands, id: \.name) { s in
                RectangleMark(
                    xStart: .value("xs", s.start),
                    xEnd:   .value("xe", s.end),
                    yStart: .value("ys", yMin),
                    yEnd:   .value("ye", yMax)
                )
                .foregroundStyle(s.color.opacity(0.07))
            }
            ForEach(bands, id: \.name) { s in
                PointMark(
                    x: .value("t", (s.start + s.end) / 2),
                    y: .value("price", labelY)
                )
                .symbolSize(0)
                .annotation(position: .overlay) {
                    Text(s.name)
                        .font(.system(size: 8, weight: .medium))
                        .foregroundColor(s.color.opacity(0.65))
                }
            }

            // 昨收参考线
            RuleMark(y: .value("昨收", preClose))
                .lineStyle(StrokeStyle(lineWidth: 0.8, dash: [4, 4]))
                .foregroundStyle(Color.secondary.opacity(0.5))

            // 价格折线
            ForEach(points) { p in
                LineMark(
                    x: .value("t", p.id),
                    y: .value("price", p.price)
                )
                .interpolationMethod(.linear)
                .foregroundStyle(lineColor)
                .lineStyle(StrokeStyle(lineWidth: 1.5))
            }

            // 面积填充
            ForEach(points) { p in
                AreaMark(
                    x: .value("t", p.id),
                    yStart: .value("base", yMin),
                    yEnd: .value("price", p.price)
                )
                .foregroundStyle(lineColor.opacity(0.12))
            }

            // 悬停 / 拖动十字准星与高亮圆点
            if let sp = selectedPoint {
                let dotColor: Color = sp.price >= preClose
                    ? Color(appState.config.upColorName)
                    : Color(appState.config.downColorName)
                RuleMark(x: .value("selX", sp.id))
                    .lineStyle(StrokeStyle(lineWidth: 0.8, dash: [3, 3]))
                    .foregroundStyle(Color.primary.opacity(0.45))
                RuleMark(y: .value("selY", sp.price))
                    .lineStyle(StrokeStyle(lineWidth: 0.6, dash: [3, 3]))
                    .foregroundStyle(Color.primary.opacity(0.28))
                PointMark(x: .value("selPtX", sp.id), y: .value("selPtY", sp.price))
                    .symbolSize(26)
                    .foregroundStyle(dotColor)
            }
        }
        .chartXScale(domain: fullDayRange)
        .chartYScale(domain: yMin...yMax)
        .chartXAxis {
            AxisMarks(values: labelPositions) { value in
                AxisGridLine()
                    .foregroundStyle(Color.secondary.opacity(0.2))
                AxisValueLabel {
                    if let i = value.as(Int.self),
                       let label = xAxisLabels.first(where: { $0.0 == i })?.1 {
                        Text(label)
                            .font(.system(size: 8))
                            .foregroundStyle(Color.secondary)
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 4)) {
                AxisGridLine()
                    .foregroundStyle(Color.secondary.opacity(0.2))
                AxisValueLabel()
                    .font(.system(size: 8))
                    .foregroundStyle(Color.secondary)
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geo in
                Rectangle()
                    .fill(.clear)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let loc):
                            updateSelection(at: loc, proxy: proxy, geo: geo)
                        case .ended:
                            selectedPoint = nil
                        }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                updateSelection(at: value.location, proxy: proxy, geo: geo)
                            }
                            .onEnded { _ in
                                selectedPoint = nil
                            }
                    )
            }
        }
    }

    private func updateSelection(at location: CGPoint, proxy: ChartProxy, geo: GeometryProxy) {
        let plotOrigin = geo[proxy.plotAreaFrame].origin
        let xInPlot = location.x - plotOrigin.x
        let plotWidth = geo[proxy.plotAreaFrame].width
        guard xInPlot >= 0, xInPlot <= plotWidth,
              let xVal = proxy.value(atX: xInPlot, as: Int.self) else {
            selectedPoint = nil
            return
        }
        selectedPoint = panel.points.min(by: { abs($0.id - xVal) < abs($1.id - xVal) })
    }

    private var statsRow: some View {
        let prices = panel.points.map(\.price)
        return HStack(spacing: 0) {
            statItem(label: preCloseLabel, value: fmt(preClose))
            Spacer()
            statItem(label: openLabel, value: fmt(panel.points.first?.price ?? 0))
            Spacer()
            statItem(label: "最高", value: fmt(prices.max() ?? 0))
            Spacer()
            statItem(label: "最低", value: fmt(prices.min() ?? 0))
            Spacer()
            statItem(label: latestLabel, value: fmt(latestPrice))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 3)
    }

    private func statItem(label: String, value: String) -> some View {
        VStack(spacing: 1) {
            Text(label).font(.system(size: 9)).foregroundColor(.secondary)
            Text(value).font(.system(size: 10, weight: .medium))
        }
    }

    private func fmt(_ v: Double) -> String {
        if v >= 1000 { return String(format: "%.0f", v) }
        if v >= 10   { return String(format: "%.2f", v) }
        return String(format: "%.3f", v)
    }
}
