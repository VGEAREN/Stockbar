import AppKit
import Combine
import SwiftUI
import XCTest
@testable import Stockbar

@MainActor
final class DropdownScrollPreservationTests: XCTestCase {
    private final class HarnessModel: ObservableObject {
        @Published var showingChart = false
    }

    private struct HarnessView: View {
        @ObservedObject var model: HarnessModel

        var body: some View {
            VStack(spacing: 4) {
                PreservingOverlayLayout(showingOverlay: model.showingChart) {
                    ScrollView {
                        VStack(spacing: 6) {
                            ForEach(0..<40, id: \.self) { i in
                                Text("Row \(i)")
                                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                            }
                        }
                        .padding(.horizontal, 6)
                    }
                    .frame(maxHeight: 520)
                    .opacity(model.showingChart ? 0 : 1)
                    .allowsHitTesting(!model.showingChart)
                    .accessibilityHidden(model.showingChart)

                    if model.showingChart {
                        Color.blue.opacity(0.1)
                            .frame(height: 240)
                    }
                }
                .clipped()

                Text("Toolbar")
                    .frame(maxWidth: .infinity, minHeight: 28)
            }
            .padding(6)
            .frame(width: 320)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func findScrollView(in view: NSView) -> NSScrollView? {
        if let sv = view as? NSScrollView { return sv }
        for sub in view.subviews {
            if let found = findScrollView(in: sub) { return found }
        }
        return nil
    }

    private func pumpLayout(_ window: NSWindow, hostingView: NSView) {
        for _ in 0..<4 {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            hostingView.layoutSubtreeIfNeeded()
            let fit = hostingView.fittingSize
            window.setContentSize(fit)
            hostingView.frame = NSRect(origin: .zero, size: fit)
            hostingView.layoutSubtreeIfNeeded()
        }
    }

    func test_scrollPositionAndContainerHeightPreservedAcrossChartOverlay() throws {
        let model = HarnessModel()
        let hostingView = NSHostingView(rootView: HarnessView(model: model))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 600),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = hostingView
        pumpLayout(window, hostingView: hostingView)

        let listHeight = hostingView.fittingSize.height
        XCTAssertGreaterThan(listHeight, 500, "List view should expand up to maxHeight 520")

        let scrollView = try XCTUnwrap(findScrollView(in: hostingView), "Expected backing NSScrollView")
        let targetY: CGFloat = 420
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        pumpLayout(window, hostingView: hostingView)

        let scrolledY = scrollView.documentVisibleRect.origin.y
        XCTAssertEqual(scrolledY, targetY, accuracy: 2.0, "ScrollView should scroll down to US stocks area")

        // Click into chart
        model.showingChart = true
        pumpLayout(window, hostingView: hostingView)

        let chartHeight = hostingView.fittingSize.height
        XCTAssertLessThan(chartHeight, 320, "Container should shrink to fit chart height instead of leaving blank space")

        // Ensure hidden scrollView is not hit at chart or toolbar points
        let toolbarHit = hostingView.hitTest(NSPoint(x: 160, y: 16))
        XCTAssertFalse(toolbarHit === scrollView || toolbarHit?.isDescendant(of: scrollView) == true,
                       "Hidden NSScrollView must not intercept clicks on Toolbar")
        let chartHit = hostingView.hitTest(NSPoint(x: 160, y: chartHeight / 2))
        XCTAssertFalse(chartHit === scrollView || chartHit?.isDescendant(of: scrollView) == true,
                       "Hidden NSScrollView must not intercept clicks on StockChartView")

        // Return to list
        model.showingChart = false
        pumpLayout(window, hostingView: hostingView)

        XCTAssertEqual(hostingView.fittingSize.height, listHeight, accuracy: 2.0, "List height should restore")
        let restoredScrollView = try XCTUnwrap(findScrollView(in: hostingView))
        XCTAssertTrue(restoredScrollView === scrollView, "Backing NSScrollView instance should be preserved")
        XCTAssertEqual(restoredScrollView.documentVisibleRect.origin.y, scrolledY, accuracy: 2.0,
                       "Returning from chart must preserve exact scroll position instead of jumping to top")
    }
}
