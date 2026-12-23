import AppKit
import SwiftUI
import XCTest
@testable import Stockbar

@MainActor
final class SettingsLayoutTests: XCTestCase {
    private func findScrollView(in view: NSView) -> NSScrollView? {
        if let sv = view as? NSScrollView { return sv }
        for sub in view.subviews {
            if let found = findScrollView(in: sub) { return found }
        }
        return nil
    }

    private func collectLeafFrames(in view: NSView, relativeTo root: NSView, into out: inout [(String, NSRect)]) {
        if view.subviews.isEmpty {
            let rect = view.convert(view.bounds, to: root)
            if rect.width > 0, rect.height > 0 {
                out.append((String(describing: type(of: view)), rect))
            }
            return
        }
        for sub in view.subviews where !sub.isHidden {
            collectLeafFrames(in: sub, relativeTo: root, into: &out)
        }
    }

    func test_settingsViewFitsWithinDropdownWithoutHorizontalClipping() throws {
        let appState = AppState()
        let rootView = VStack(alignment: .leading, spacing: 4) {
            SettingsView(showSettings: .constant(true))
        }
        .padding(6)
        .frame(width: 320)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(nsColor: .windowBackgroundColor))
        .environmentObject(appState)

        let hostingView = NSHostingView(rootView: rootView)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 640),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = hostingView
        for _ in 0..<4 {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            hostingView.layoutSubtreeIfNeeded()
            let fit = hostingView.fittingSize
            window.setContentSize(fit)
            hostingView.frame = NSRect(origin: .zero, size: fit)
            hostingView.layoutSubtreeIfNeeded()
        }

        XCTAssertEqual(hostingView.fittingSize.width, 320, accuracy: 1.0,
                       "Dropdown container with SettingsView must stay 320pt wide")

        let scrollView = try XCTUnwrap(findScrollView(in: hostingView), "Expected SettingsView ScrollView")
        let clipWidth = scrollView.contentView.bounds.width
        let docWidth = scrollView.documentView?.frame.width ?? 0
        XCTAssertGreaterThanOrEqual(clipWidth, 300, "SettingsView ScrollView should fill DropdownView width (~308pt)")
        XCTAssertLessThanOrEqual(docWidth, clipWidth + 1.0,
                                 "SettingsView content (\(docWidth)pt) must not overflow ScrollView (\(clipWidth)pt) horizontally")

        // Ensure no visible control overflows left (< 0) or right (> 320) of the panel
        var leaves: [(String, NSRect)] = []
        collectLeafFrames(in: scrollView, relativeTo: hostingView, into: &leaves)
        XCTAssertFalse(leaves.isEmpty)
        for (name, rect) in leaves {
            XCTAssertGreaterThanOrEqual(rect.minX, 0, "\(name) clipped on left edge: \(rect)")
            XCTAssertLessThanOrEqual(rect.maxX, 320.5, "\(name) clipped on right edge: \(rect)")
        }

        // Optional visual snapshot dump for manual verification
        if let dumpPath = ProcessInfo.processInfo.environment["STOCKBAR_SETTINGS_SNAPSHOT"],
           let rep = hostingView.bitmapImageRepForCachingDisplay(in: hostingView.bounds) {
            hostingView.cacheDisplay(in: hostingView.bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: dumpPath))
            }
        }
    }
}
