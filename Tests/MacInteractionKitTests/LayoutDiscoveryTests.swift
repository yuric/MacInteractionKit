import AppKit
import SwiftUI
import Testing
@testable import MacInteractionKit

@MainActor
struct LayoutDiscoveryTests {
    private func withWindow(_ test: (NSWindow, NSView) throws -> Void) rethrows {
        _ = NSApplication.shared
        let rect = NSRect(x: 0, y: 0, width: 500, height: 300)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setFrameOrigin(NSPoint(x: -50000, y: -50000))
        let root = NSView(frame: rect)
        window.contentView = root
        window.orderBack(nil)
        try test(window, root)
    }

    @discardableResult
    private func button(in parent: NSView, x: Int, id: String? = nil) -> NSButton {
        let button = NSButton(title: "private", target: nil, action: nil)
        button.frame = NSRect(x: x, y: 10, width: 60, height: 24)
        if let id { button.setAccessibilityIdentifier(id) }
        parent.addSubview(button)
        return button
    }

    @Test func appKitScopeAndIdentifiers() {
        withWindow { window, root in
            let surface = NSView(frame: NSRect(x: 10, y: 20, width: 300, height: 120))
            root.addSubview(surface)
            button(in: root, x: 10, id: "metric.sibling")
            button(in: surface, x: 20, id: "metric.unapproved")
            button(in: surface, x: 100, id: "metric.approved")
            button(in: surface, x: 170).isHidden = true
            button(in: surface, x: 240).alphaValue = 0
            button(in: surface, x: 310)
            surface.addSubview(NSTextField(labelWithString: "private label"))
            let nodes = LayoutDiscovery.nodes(in: surface, allowedIDs: ["approved", "sibling"])
            #expect(nodes.count == 2)
            #expect(nodes.map(\.role) == ["AXButton", "AXButton"])
            #expect(nodes.compactMap(\.id) == ["approved"])
            #expect(nodes.first { $0.id == "approved" }?.rect == [100, 86, 60, 24])
            surface.isHidden = true
            #expect(LayoutDiscovery.nodes(in: surface, allowedIDs: []).isEmpty)
            surface.isHidden = false
            window.orderOut(nil)
            #expect(LayoutDiscovery.nodes(in: surface, allowedIDs: []).isEmpty)
            surface.removeFromSuperview()
            #expect(LayoutDiscovery.nodes(in: surface, allowedIDs: []).isEmpty)
        }
    }

    private final class FlippedView: NSView {
        override var isFlipped: Bool { true }
    }

    @Test func clippedAndFlippedGeometry() {
        withWindow { _, root in
            let surface = FlippedView(frame: NSRect(x: -10, y: 0, width: 100.5, height: 120))
            root.clipsToBounds = true
            root.addSubview(surface)
            button(in: surface, x: -5)
            button(in: surface, x: 70)
            let nodes = LayoutDiscovery.nodes(in: surface, allowedIDs: [])
            #expect(nodes.map(\.rect).sorted { $0[0] < $1[0] } == [[10, 10, 45, 24], [70, 10, 31, 24]])
            surface.setBoundsSize(NSSize(width: 100_001, height: 120))
            #expect(LayoutDiscovery.nodes(in: surface, allowedIDs: []).isEmpty)
        }
    }

    private final class CustomSurface: NSView {
        var elements: [Any] = []
        var visits = 0
        override func accessibilityVisibleChildren() -> [Any]? {
            visits += 1
            #expect(LayoutDiscovery.nodes(in: self, allowedIDs: []).isEmpty)
            return [self] + elements
        }
    }

    @Test func customHierarchyDoesNotEscapeScopeOrReenter() {
        withWindow { _, root in
            let surface = CustomSurface(frame: root.bounds)
            root.addSubview(surface)
            let outside = button(in: root, x: 10, id: "metric.outside")
            let inside = button(in: surface, x: 20, id: "metric.inside")
            let duplicate = button(in: surface, x: 20)
            surface.elements = [outside.cell!, duplicate.cell!, inside.cell!, inside.cell!]
            let nodes = LayoutDiscovery.nodes(in: surface, allowedIDs: ["inside", "outside"])
            #expect(surface.visits == 1)
            #expect(nodes == [.init(role: "AXButton", rect: [20, 266, 60, 24], id: "inside")])
            #expect(LayoutDiscovery.rect(.infinite, in: surface) == nil)
            #expect(LayoutDiscovery.rect(.null, in: surface) == nil)
            #expect(LayoutDiscovery.rect(CGRect(x: 0, y: 0, width: CGFloat.nan, height: 2), in: surface) == nil)
        }
    }

    private struct Marker: NSViewRepresentable {
        let attachment: AttachmentView
        func makeNSView(context: Context) -> AttachmentView { attachment }
        func updateNSView(_ view: AttachmentView, context: Context) {}
    }

    @Test func swiftUIAndBackgroundAttachment() {
        withWindow { window, root in
            let marker = AttachmentView()
            let host = NSHostingView(rootView: HStack {
                VStack {
                    Button("private title") {}.buttonStyle(.plain)
                    Button("another title") {}.accessibilityIdentifier("metric.save")
                }
                .padding()
                .background(Marker(attachment: marker).accessibilityHidden(true))
                Button("sibling") {}.accessibilityIdentifier("metric.sibling")
            }
            // Tests run outside a launched application with no AX client.
            .environment(\.accessibilityEnabled, true))
            host.frame = root.bounds
            root.addSubview(host)
            window.layoutIfNeeded()
            window.displayIfNeeded()
            let nodes = LayoutDiscovery.nodes(in: marker, allowedIDs: ["save", "sibling"])
            #expect(nodes.map(\.role) == ["AXButton", "AXButton"])
            #expect(nodes.compactMap(\.id) == ["save"])
            let all = LayoutDiscovery.nodes(in: root, allowedIDs: ["save", "sibling"])
            #expect(all.count == 3)
            #expect(Set(all.compactMap(\.id)) == ["save", "sibling"])
        }
    }

    @Test func nativeTabFramesBelongToTheirTabItems() {
        withWindow { window, root in
            let tabs = NSTabView(frame: root.bounds)
            for i in 0..<3 {
                let item = NSTabViewItem(identifier: i)
                item.label = "private tab \(i)"
                item.view = NSView()
                tabs.addTabViewItem(item)
            }
            root.addSubview(tabs)
            window.layoutIfNeeded()
            window.displayIfNeeded()
            let nodes = LayoutDiscovery.nodes(in: root, allowedIDs: [])
            #expect(nodes.count == 3)
            for (i, node) in nodes.prefix(3).enumerated() {
                #expect(node.role == "AXTab" && node.id == nil)
                let r = node.rect
                let center = NSPoint(x: CGFloat(r[0]) + CGFloat(r[2]) / 2,
                                     y: root.bounds.height - CGFloat(r[1]) - CGFloat(r[3]) / 2)
                #expect(tabs.tabViewItem(at: tabs.convert(center, from: root)) === tabs.tabViewItem(at: i))
            }
            tabs.isHidden = true
            #expect(LayoutDiscovery.nodes(in: root, allowedIDs: []).isEmpty)
        }
    }

    @Test func swiftUITabGeometryAndSelectedContent() {
        withWindow { window, root in
            let host = NSHostingView(rootView: TabView {
                Button("private") {}.tabItem { Text("one") }
                Button("private") {}.tabItem { Text("two") }
            }.environment(\.accessibilityEnabled, true))
            host.frame = root.bounds
            root.addSubview(host)
            window.layoutIfNeeded()
            window.displayIfNeeded()
            let nodes = LayoutDiscovery.nodes(in: root, allowedIDs: [])
            #expect(nodes.filter { $0.role == "AXTab" && $0.id == nil }.count == 2)
            #expect(nodes.filter { $0.role == "AXButton" }.count == 1)
        }
    }

    @Test func taggedControlsSurviveCapacityLimit() {
        withWindow { _, root in
            for x in 0..<135 { button(in: root, x: x) }
            button(in: root, x: 200, id: "metric.keep")
            let nodes = LayoutDiscovery.nodes(in: root, allowedIDs: ["keep"])
            #expect(nodes.count == 128)
            #expect(nodes.compactMap(\.id) == ["keep"])
        }
    }
}
