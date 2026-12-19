import AppKit

/// Keep one instance per approved AppKit window. Update it when consent, eligibility
/// or the active route changes. It never monitors another window or the desktop.
@MainActor
public final class MacInteractionWindow {
    private let scope = ConnectedScope(captureArea: .windowContent)
    private let attachment = AttachmentView()
    private let configuration: ConnectedConfiguration
    private var controls: Set<String> = []
    private let movement: Bool
    private var stopped = false

    /// Pass a public ingestion token or use MACINTERACTIONKIT_TOKEN from the environment
    /// or Info.plist. Call update before showing sensitive content or replacing the root.
    /// `screenshots` uploads a JPEG of the content view after clicks and section changes.
    public init?(
        _ window: NSWindow, projectKey: String? = nil, enabled: Bool, movement: Bool = false,
        paused: Bool = false, visualReplay: Bool = false, screenshots: Bool = false, server: URL? = nil
    ) {
        let config: ConnectedConfiguration?
        if let projectKey {
            config = ConnectedConfiguration(key: projectKey,
                                            server: server ?? URL(string: "https://macinteractionkit.ageoflever.com")!,
                                            visualReplay: visualReplay, screenshots: screenshots)
        } else {
            config = ConnectedConfiguration(server: server, visualReplay: visualReplay, screenshots: screenshots)
        }
        guard let config, let root = window.contentView else { return nil }
        self.configuration = config
        self.movement = movement
        attachment.frame = root.bounds
        attachment.autoresizingMask = [.width, .height]
        attachment.setAccessibilityElement(false)
        scope.mount(attachment)
        root.addSubview(attachment, positioned: .below, relativeTo: nil)
        update(enabled: enabled, paused: paused)
    }

    isolated deinit { stop() }

    /// Optional. Tags an AppKit control using its accessibility identifier slot.
    public func identify(_ view: NSView, as name: StaticString) {
        guard !stopped, let window = attachment.window, window === view.window,
              let id = ProductName.checked(name.description), controls.count < 512 || controls.contains(id) else { return }
        controls.insert(id)
        view.setAccessibilityIdentifier(ProductName.prefix + id)
        attachment.controls = controls.sorted()
        attachment.refresh()
    }

    /// Supply static product vocabulary. Disable on withdrawal and pause for exclusions.
    public func update(section: StaticString = "app", enabled: Bool, paused: Bool = false) {
        guard !stopped else { return }
        let name = ProductName.checked(section.description)
        scope.configure(attachment, configuration: enabled && name != nil ? configuration : nil,
                        section: paused ? nil : name, catalog: [], controls: controls.sorted(),
                        movement: movement, paused: enabled && paused, frames: [])
    }

    public func outcome(_ name: StaticString) {
        guard let section = attachment.section else { return }
        scope.outcome(name, configuration: configuration, section: section)
    }

    /// End the current recording and request a best-effort upload while consent is valid.
    public func finish() { scope.finish() }

    /// Permanently detach and discard unsent data.
    public func stop() {
        guard !stopped else { return }
        stopped = true
        scope.unmount(attachment)
        attachment.removeFromSuperview()
    }
}
