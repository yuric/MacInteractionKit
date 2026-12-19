import AppKit
import SwiftUI

/// Only static product vocabulary, opaque IDs, timing and geometry belong here.
public struct Interaction: Codable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case sectionEntered, sectionLeft, controlsChanged, pointerDown, movement, outcome, layout, frame
    }

    /// A visible control. Rectangles use whole points from the top left of the viewport.
    /// Only IDs explicitly declared by the host can leave the app.
    public struct LayoutNode: Codable, Equatable, Sendable {
        public let role: String
        public let rect: [Int]
        public let id: String?

        init(role: String, rect: [Int], id: String? = nil) {
            self.role = role
            self.rect = rect
            self.id = id
        }
    }

    public let schema: Int
    public let app: String
    public let build: String
    public let recording: UUID
    public let sequence: Int
    public let elapsedMS: Int
    public let section: String
    public let kind: Kind
    /// Declared route IDs on the first section event of each enabled recording.
    public let catalog: [String]?
    /// IDs currently contributed by tagged views. This is not a release manifest.
    public let controls: [String]?
    public let role: String?
    public let control: String?
    public let point: CGPoint?
    public let viewport: CGSize?
    public let button: Int?
    public let keyWindowMS: Int?
    /// Focused time, excluding periods over 60 seconds since focus or pointer activity.
    public internal(set) var activeMS: Int? = nil
    /// A complete, bounded replacement of the previous visual layout. Empty clears it.
    public internal(set) var nodes: [LayoutNode]? = nil
    /// Lowercase hex SHA-256 of a screenshot's JPEG bytes. Frame events only.
    public internal(set) var frame: String? = nil
    /// Pixel width and height of that JPEG. The viewport stays in whole points.
    public internal(set) var pixels: [Int]? = nil
    // Only the connected transport exposes a separate wire kind for checkpoints.
    var isTimingCheckpoint = false

    private enum CodingKeys: String, CodingKey {
        case schema, app, build, recording, sequence, elapsedMS, section, kind
        case catalog, controls, role, control, point, viewport, button, keyWindowMS, activeMS, nodes
        case frame, pixels
    }
}

enum ProductName {
    static let prefix = "metric."
    static func checked(_ s: String, maxLength: Int = 64) -> String? {
        guard (1...maxLength).contains(s.utf8.count),
              s.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
                  || (48...57).contains($0) || [45,46,95].contains($0) }) else { return nil }
        return s
    }

    static func control(_ id: String?) -> String? {
        guard let id, id.hasPrefix(prefix) else { return nil }
        return checked(String(id.dropFirst(prefix.count)))
    }
}

struct Interval {
    private struct Focus {
        let started: TimeInterval
        var activeUntil: TimeInterval
        var accountedThrough: TimeInterval
    }

    private var focus: Focus?
    private var accrued: TimeInterval = 0
    private var active: TimeInterval = 0
    private var reported = (key: 0, active: 0)

    mutating func activity(at time: TimeInterval) {
        accrueActive(at: time)
        focus?.activeUntil = time + 60
    }

    mutating func setFocused(_ focused: Bool, at time: TimeInterval) {
        if focused, focus == nil {
            focus = Focus(started: time, activeUntil: time + 60, accountedThrough: time)
        } else if !focused, let focus {
            accrueActive(at: time)
            accrued += max(0, time - focus.started)
            self.focus = nil
        }
    }

    mutating func checkpoint(at time: TimeInterval) -> (key: Int, active: Int) {
        accrueActive(at: time)
        let open = focus.map { max(0, time - $0.started) } ?? 0
        let key = Int(((accrued + open) * 1000).rounded()) - reported.key
        // Round totals so successive checkpoints do not accumulate rounding error.
        // Keep active time within the key time in each event.
        let activeDelta = min(key, Int((active * 1000).rounded()) - reported.active)
        reported.key += key
        reported.active += activeDelta
        return (key, activeDelta)
    }

    mutating func finish(at time: TimeInterval) -> (key: Int, active: Int) {
        setFocused(false, at: time)
        defer { self = Interval() }
        return checkpoint(at: time)
    }

    private mutating func accrueActive(at time: TimeInterval) {
        guard let focus else { return }
        active += max(0, min(time, focus.activeUntil) - focus.accountedThrough)
        self.focus?.accountedThrough = time
    }
}

struct TaggedBounds {
    let id: String
    let bounds: Anchor<CGRect>
}

struct TaggedFrame: Equatable {
    let id: String
    let frame: CGRect
}

private struct ControlKey: PreferenceKey {
    static var defaultValue: [TaggedBounds] { [] }

    static func reduce(value: inout [TaggedBounds], nextValue: () -> [TaggedBounds]) {
        guard value.count < 512 else { return }
        value.append(contentsOf: nextValue().prefix(512 - value.count))
    }
}

extension View {
    /// Resolve bounds at the attachment, after SwiftUI has laid out the tagged controls.
    /// The IDs are a static vocabulary even when the view uses dynamic text.
    @MainActor
    func interactionBackground<Content: View>(
        visual: Bool, @ViewBuilder content: @escaping ([String], [TaggedFrame]) -> Content
    ) -> some View {
        backgroundPreferenceValue(ControlKey.self) { tags in
            let names = Set(tags.map(\.id)).sorted()
            GeometryReader { proxy in
                content(names, visual ? tags.map { TaggedFrame(id: $0.id, frame: proxy[$0.bounds]) } : [])
                    .frame(width: proxy.size.width, height: proxy.size.height)
            }
            .allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    fileprivate func interactionTag(_ id: String?) -> some View {
        accessibilityIdentifier(ProductName.prefix + (id ?? ""))
            .anchorPreference(key: ControlKey.self, value: .bounds) { anchor in
                id.map { [TaggedBounds(id: $0, bounds: anchor)] } ?? []
            }
    }
}

public extension View {
    /// Optional. Apply to shared controls. Uses SwiftUI's accessibility identifier slot.
    func interactionID(_ name: StaticString) -> some View {
        let id = ProductName.checked(name.description)
        return interactionTag(id)
    }

    /// A single call site inside a ForEach can name a whole family of static tabs.
    func interactionID<Option: RawRepresentable & CaseIterable>(option: Option) -> some View
    where Option.RawValue == String {
        let id = Option.allCases.contains(where: { $0.rawValue == option.rawValue })
            ? ProductName.checked(option.rawValue) : nil
        return interactionTag(id)
    }

    /// Mount once per window, at the root of an approved, non-sensitive surface.
    /// Use paused for temporary exclusions while still opted in. This finishes the prior
    /// approved section. Disabling instead detaches silently, including on withdrawal.
    /// A section must be a fixed vocabulary of app-defined enum cases.
    @MainActor
    func recordInteractions<Section: RawRepresentable & CaseIterable>(
        _ recorder: InteractionRecorder?, section: Section, enabled: Bool, movement: Bool = false,
        paused: Bool = false
    ) -> some View where Section.RawValue == String {
        let catalog = enabled && !paused ? Section.allCases.compactMap { ProductName.checked($0.rawValue) }.sorted() : []
        let name = catalog.contains(section.rawValue) ? section.rawValue : nil
        return interactionBackground(visual: recorder?.visualReplay == true && name != nil) { ids, frames in
            Attachment(recorder: recorder, section: name, catalog: catalog,
                       controls: ids, movement: movement, paused: enabled && paused, frames: frames)
        }
    }
}
