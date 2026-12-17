import AppKit

/// Snapshots are self-contained. A dropped event never makes later frames undecodable.
struct VisualLayout: Equatable {
    let viewport: CGSize
    let nodes: [Interaction.LayoutNode]

    @MainActor
    init?(surface: NSView, host: AttachmentView, allowedIDs: Set<String>) {
        let bounds = surface.bounds
        guard bounds.width > 0, bounds.height > 0, bounds.width <= 100_000, bounds.height <= 100_000,
              host.window === surface.window, LayoutDiscovery.visible(host), LayoutDiscovery.visible(surface) else { return nil }
        viewport = CGSize(width: ceil(bounds.width), height: ceil(bounds.height))
        let discovered = LayoutDiscovery.nodes(in: surface, allowedIDs: allowedIDs)
        let known = Set(discovered.compactMap(\.id))
        var named = discovered.filter { $0.id != nil }
        var anonymous = discovered.filter { $0.id == nil }
        // SwiftUI can merge custom controls into one accessibility element. Preserve
        // explicit static markers when there is no corresponding native element.
        for tag in host.frames where named.count < 128 && !known.contains(tag.id) && allowedIDs.contains(tag.id) {
            let b = host.bounds
            let local = CGRect(x: b.minX + tag.frame.minX,
                               y: host.isFlipped ? b.minY + tag.frame.minY : b.maxY - tag.frame.maxY,
                               width: tag.frame.width, height: tag.frame.height)
            guard local.minX.isFinite, local.maxX.isFinite, local.minY.isFinite, local.maxY.isFinite,
                  !local.isEmpty else { continue }
            let visible = local.intersection(b).intersection(host.visibleRect)
            guard !visible.isNull, !visible.isEmpty else { continue }
            let clipped = surface.convert(visible, from: host).intersection(bounds).intersection(surface.visibleRect)
            guard let rect = LayoutDiscovery.rect(clipped, in: surface) else { continue }
            let match = anonymous.firstIndex { $0.rect == rect }
            let role = match.map { anonymous.remove(at: $0).role } ?? "control"
            let node = Interaction.LayoutNode(role: role, rect: rect, id: tag.id)
            if !named.contains(node) { named.append(node) }
        }
        nodes = named + anonymous.prefix(128 - named.count)
    }

    /// Use an unambiguous static marker only when native hit testing has no identifier.
    func control(at point: CGPoint) -> String? {
        let hits = nodes.compactMap { node -> String? in
            let r = node.rect
            guard let id = node.id, point.x >= CGFloat(r[0]), point.y >= CGFloat(r[1]),
                  point.x < CGFloat(r[0] + r[2]), point.y < CGFloat(r[1] + r[3]) else { return nil }
            return id
        }
        return hits.count == 1 ? hits.first : nil
    }
}
