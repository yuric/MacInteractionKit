import AppKit
import SwiftUI

/// Only static product vocabulary, opaque IDs, timing and geometry belong here.
public struct Interaction: Codable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case sectionEntered, sectionLeft, controlsChanged, pointerDown, movement, outcome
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
}

enum ProductName {
    static let prefix = "metric."
    static func checked(_ s: String) -> String? {
        guard (1...64).contains(s.utf8.count),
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
    private var started: TimeInterval?
    private var lastActivity: TimeInterval?
    private var accrued: TimeInterval = 0
    private var active: TimeInterval = 0

    mutating func activity(at time: TimeInterval) {
        guard let lastActivity else { return }
        active += min(60, max(0, time - lastActivity))
        self.lastActivity = time
    }

    mutating func setFocused(_ focused: Bool, at time: TimeInterval) {
        if focused, started == nil {
            started = time
            lastActivity = time
        } else if !focused, let start = started {
            activity(at: time)
            accrued += max(0, time - start)
            started = nil
            lastActivity = nil
        }
    }

    mutating func finish(at time: TimeInterval) -> (key: Int, active: Int) {
        setFocused(false, at: time)
        defer { self = Interval() }
        return (Int((accrued * 1000).rounded()), Int((active * 1000).rounded()))
    }
}

private struct ControlKey: PreferenceKey {
    static var defaultValue: Set<String> { [] }
    static func reduce(value: inout Set<String>, nextValue: () -> Set<String>) {
        value.formUnion(nextValue())
    }
}

public extension View {
    /// Optional. Apply to shared controls. Uses SwiftUI's accessibility identifier slot.
    func interactionID(_ name: StaticString) -> some View {
        let id = ProductName.checked(name.description)
        return accessibilityIdentifier(ProductName.prefix + (id ?? ""))
            .preference(key: ControlKey.self, value: id.map { [$0] } ?? [])
    }

    /// A single call site inside a ForEach can name a whole family of static tabs.
    func interactionID<Option: RawRepresentable & CaseIterable>(option: Option) -> some View
    where Option.RawValue == String {
        let id = Option.allCases.contains(where: { $0.rawValue == option.rawValue })
            ? ProductName.checked(option.rawValue) : nil
        return accessibilityIdentifier(ProductName.prefix + (id ?? ""))
            .preference(key: ControlKey.self, value: id.map { [$0] } ?? [])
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
        return backgroundPreferenceValue(ControlKey.self) { ids in
            Attachment(recorder: recorder, section: name, catalog: catalog,
                       controls: ids.sorted(), movement: movement, paused: enabled && paused)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}
