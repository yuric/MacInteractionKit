import AppKit
import SwiftUI

// An NSViewRepresentable background is a marker, not the parent of SwiftUI controls.
private protocol HostingSurface {}
extension NSHostingView: HostingSurface {}

@MainActor
enum LayoutDiscovery {
    private static let roles: Set<String> = [
        "AXButton", "AXRadioButton", "AXCheckBox", "AXPopUpButton", "AXMenuButton",
        "AXSlider", "AXLink", "AXTab", "AXSwitch", "AXRow", "AXIncrementor"
    ]
    private static var scanning = false

    static func nodes(in surface: NSView, allowedIDs: Set<String>) -> [Interaction.LayoutNode] {
        guard !scanning else { return [] }
        scanning = true
        defer { scanning = false }
        guard let window = surface.window, window.isVisible, !window.isMiniaturized,
              window.alphaValue > 0, window.attachedSheet == nil, window.sheetParent == nil,
              visible(surface) else { return [] }
        let bounds = surface.bounds
        guard valid(bounds), bounds.width <= 100_000, bounds.height <= 100_000 else { return [] }
        let clip = surface.visibleRect.intersection(bounds)
        guard valid(clip) else { return [] }

        // SwiftUI flattens the accessibility tree into its hosting view. Only report
        // controls fully inside a marker. This scope is geometric, so overlapping
        // content within it must belong to the same approved section.
        let root = surface is AttachmentView ? hostingView(of: surface) ?? surface : surface
        var queue: [AnyObject] = [root]
        var visited: Set<ObjectIdentifier> = []
        var tagged: [Interaction.LayoutNode] = []
        var anonymous: [Interaction.LayoutNode] = []
        var seen: Set<Geometry> = []
        var index = 0
        // Cap the total number enqueued, including duplicate and cyclic child links.
        let budget = 1024
        while index < queue.count, tagged.count < 128 {
            let item = queue[index]
            index += 1
            guard visited.insert(ObjectIdentifier(item)).inserted,
                  let element = item as? NSAccessibilityElementProtocol,
                  !(item is NSWindow), !(item is NSApplication) else { continue }
            if item.responds(to: #selector(NSAccessibilityProtocol.accessibilityWindow)),
               item.accessibilityWindow() as AnyObject? !== window { continue }

            // AppKit commonly exposes the cell as the AX element and the identifier
            // on its owning NSControl. Check containment even for flattened AX trees.
            let owner = (item as? NSView) ?? (item as? NSCell)?.controlView
            var region = clip
            if let owner {
                guard owner.isDescendant(of: root), visible(owner) else { continue }
                // A button cell's accessibility frame includes its focus ring.
                let area = owner.visibleRect.intersection(owner.bounds)
                guard valid(area) else { continue }
                region = region.intersection(surface.convert(area, from: owner))
                guard valid(region) else { continue }
            }

            let screen = element.accessibilityFrame()
            guard valid(screen) else { continue }
            let frame = surface.convert(window.convertFromScreen(screen), from: nil)
            guard valid(frame) else { continue }
            let clipped = frame.intersection(region)
            guard valid(clipped) else { continue }
            if root === surface || bounds.contains(frame),
               item.responds(to: #selector(NSAccessibilityProtocol.accessibilityRole)),
               let role = item.accessibilityRole()?.rawValue, roles.contains(role),
               let rect = rect(clipped, in: surface) {
                let id = allowedIDs.isEmpty ? nil : approved(element.accessibilityIdentifier?(), allowedIDs)
                    ?? approved((item as? NSCell)?.controlView?.accessibilityIdentifier(), allowedIDs)
                let node = Interaction.LayoutNode(role: role, rect: rect, id: id)
                let key = Geometry(role: role, rect: rect)
                if id != nil {
                    if seen.insert(key).inserted { tagged.append(node) }
                } else {
                    anonymous.append(node)
                }
            }

            guard queue.count < budget,
                  item.responds(to: #selector(NSAccessibilityProtocol.accessibilityChildren)) else { continue }
            let remaining = budget - queue.count
            let children: [Any]
            if let visible = (item as? NSAccessibilityProtocol)?.accessibilityVisibleChildren() {
                children = visible
            } else if let view = item as? NSView {
                children = view.accessibilityArrayAttributeValues(.children, index: 0, maxCount: remaining)
            } else {
                children = item.accessibilityChildren() ?? []
            }
            if let tabs = item as? NSTabView, tabs.numberOfTabViewItems <= min(remaining, children.count) {
                anonymous += tabNodes(tabs, in: surface, region: region, contained: root !== surface)
            }
            for child in children.prefix(remaining) { queue.append(child as AnyObject) }
        }
        for node in anonymous {
            if tagged.count == 128 { break }
            if seen.insert(Geometry(role: node.role, rect: node.rect)).inserted { tagged.append(node) }
        }
        return tagged
    }

    // NSTabViewItem can lack the AX frame protocol. Its tab strip exposes the
    // actual segment frames. Require a matching native tab hit before using one.
    private static func tabNodes(_ tabs: NSTabView, in surface: NSView, region: CGRect,
                                 contained: Bool) -> [Interaction.LayoutNode] {
        let count = tabs.numberOfTabViewItems
        guard (1...128).contains(count), let window = surface.window,
              let items = tabs.accessibilityTabs(), items.count == count,
              let strip = tabs.subviews.prefix(16).compactMap({ $0 as? NSSegmentedControl }).first,
              strip.segmentCount == count, visible(strip),
              let segments = strip.cell?.accessibilityChildren(), segments.count == count else { return [] }
        let area = strip.bounds.intersection(strip.visibleRect)
        guard valid(area) else { return [] }
        let clip = region.intersection(surface.convert(area, from: strip))
        guard valid(clip) else { return [] }
        var nodes: [Interaction.LayoutNode] = []
        for (item, segment) in zip(items, segments) {
            guard !(item is NSAccessibilityElementProtocol),
                  let tab = item as? NSTabViewItem, tab.tabView === tabs,
                  let ax = segment as? NSAccessibilityProtocol,
                  ax.accessibilityWindow() as AnyObject? === window else { continue }
            let screen = ax.accessibilityFrame()
            guard valid(screen) else { continue }
            let frame = surface.convert(window.convertFromScreen(screen), from: nil)
            guard valid(frame), !contained || surface.bounds.contains(frame),
                  let rect = rect(frame.intersection(clip), in: surface) else { continue }
            let center = CGPoint(x: frame.midX, y: frame.midY)
            guard tabs.tabViewItem(at: tabs.convert(center, from: surface)) === tab else { continue }
            nodes.append(.init(role: "AXTab", rect: rect))
        }
        return nodes
    }

    private struct Geometry: Hashable {
        let role: String
        let rect: [Int]
    }

    private static func approved(_ identifier: String?, _ allowedIDs: Set<String>) -> String? {
        guard let id = ProductName.control(identifier), allowedIDs.contains(id) else { return nil }
        return id
    }

    private static func valid(_ rect: CGRect) -> Bool {
        rect.size.width > 0 && rect.size.height > 0 && rect.minX.isFinite && rect.minY.isFinite
            && rect.maxX.isFinite && rect.maxY.isFinite
    }

    /// Round edges outward only after clipping. A fractional last point is part
    /// of the ceil-sized viewport used by visual replay.
    static func rect(_ clipped: CGRect, in surface: NSView) -> [Int]? {
        let bounds = surface.bounds
        guard valid(bounds), bounds.width <= 100_000, bounds.height <= 100_000,
              valid(clipped) else { return nil }
        let x = floor(clipped.minX - bounds.minX)
        let y = floor(surface.isFlipped ? clipped.minY - bounds.minY : bounds.maxY - clipped.maxY)
        let right = ceil(clipped.maxX - bounds.minX)
        let bottom = ceil(surface.isFlipped ? clipped.maxY - bounds.minY : bounds.maxY - clipped.minY)
        guard x >= 0, y >= 0, right <= ceil(bounds.width), bottom <= ceil(bounds.height),
              right > x, bottom > y else { return nil }
        return [Int(x), Int(y), Int(right - x), Int(bottom - y)]
    }

    static func visible(_ view: NSView) -> Bool {
        var current: NSView? = view
        while let ancestor = current {
            guard !ancestor.isHidden, ancestor.alphaValue > 0 else { return false }
            current = ancestor.superview
        }
        return true
    }

    private static func hostingView(of marker: NSView) -> NSView? {
        var current = marker.superview
        while let view = current {
            if view is HostingSurface { return view }
            current = view.superview
        }
        return nil
    }
}
