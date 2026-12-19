import AppKit
import SwiftUI

private enum DefaultSection: String, CaseIterable { case app }

/// Records a static, app-defined result in the current opted-in section.
public struct MacInteractionOutcome: Sendable {
    fileprivate let record: @MainActor @Sendable (StaticString) -> Void

    @MainActor
    public func callAsFunction(_ name: StaticString) {
        record(name)
    }
}

public extension EnvironmentValues {
    @Entry var macInteractionOutcome = MacInteractionOutcome { _ in }
}

public extension View {
    /// Mount once at the root of an eligible window. Supply the project's public
    /// ingestion key and the host app's recording consent. Use a static enum for
    /// sections, and pass paused while a temporary sensitive surface is shown.
    /// `screenshots` uploads a JPEG of this view after clicks and section changes.
    @MainActor
    func macInteractionKit<Section: RawRepresentable & CaseIterable>(
        _ projectKey: String, section: Section, enabled: Bool, movement: Bool = false, paused: Bool = false, visualReplay: Bool = false,
        screenshots: Bool = false, server: URL = URL(string: "https://macinteractionkit.ageoflever.com")!
    ) -> some View where Section.RawValue == String {
        modifier(ConnectedModifier(
            configuration: enabled ? ConnectedConfiguration(key: projectKey, server: server, visualReplay: visualReplay,
                                                            screenshots: screenshots) : nil,
            section: section, enabled: enabled, movement: movement, paused: paused
        ))
    }

    /// Uses a single fixed section for an app without separately named routes.
    @MainActor
    func macInteractionKit(
        _ projectKey: String, enabled: Bool, movement: Bool = false, paused: Bool = false, visualReplay: Bool = false,
        screenshots: Bool = false, server: URL = URL(string: "https://macinteractionkit.ageoflever.com")!
    ) -> some View {
        macInteractionKit(projectKey, section: DefaultSection.app, enabled: enabled, movement: movement,
                          paused: paused, visualReplay: visualReplay, screenshots: screenshots, server: server)
    }

    /// Uses `MACINTERACTIONKIT_TOKEN` from the launch environment or the host app's
    /// Info.plist. Capture requires consent and a valid token.
    @MainActor
    func macInteractionKit<Section: RawRepresentable & CaseIterable>(
        section: Section, enabled: Bool, movement: Bool = false, paused: Bool = false, visualReplay: Bool = false,
        screenshots: Bool = false, server: URL? = nil
    ) -> some View where Section.RawValue == String {
        modifier(ConnectedModifier(
            configuration: enabled ? ConnectedConfiguration(server: server, visualReplay: visualReplay,
                                                            screenshots: screenshots) : nil,
            section: section, enabled: enabled, movement: movement, paused: paused
        ))
    }

    /// Uses the configured token and a single fixed section.
    @MainActor
    func macInteractionKit(
        enabled: Bool, movement: Bool = false, paused: Bool = false, visualReplay: Bool = false,
        screenshots: Bool = false, server: URL? = nil
    ) -> some View {
        macInteractionKit(section: DefaultSection.app, enabled: enabled, movement: movement,
                          paused: paused, visualReplay: visualReplay, screenshots: screenshots, server: server)
    }
}

private struct ConnectedModifier: ViewModifier {
    let configuration: ConnectedConfiguration?
    let section: String?
    let catalog: [String]
    let movement: Bool
    let paused: Bool
    @State private var scope = ConnectedScope()

    init<Section: RawRepresentable & CaseIterable>(
        configuration: ConnectedConfiguration?, section: Section, enabled: Bool, movement: Bool, paused: Bool
    ) where Section.RawValue == String {
        let declared = Set(Section.allCases.compactMap { ProductName.checked($0.rawValue) })
        self.configuration = configuration
        self.section = !paused && declared.contains(section.rawValue) ? section.rawValue : nil
        catalog = Array(declared.sorted().prefix(512))
        self.movement = movement
        self.paused = enabled && paused
    }

    func body(content: Content) -> some View {
        content
            .environment(\.macInteractionOutcome, MacInteractionOutcome { [weak scope, configuration, section] name in
                guard let configuration, let section else { return }
                scope?.outcome(name, configuration: configuration, section: section)
            })
            .interactionBackground(visual: configuration?.visualReplay == true && section != nil) { ids, frames in
                ConnectedAttachment(scope: scope, configuration: configuration, section: section,
                                    catalog: catalog, controls: ids, movement: movement, paused: paused,
                                    frames: frames)
            }
    }
}

@MainActor
final class ConnectedScope {
    @MainActor
    private struct Session {
        let configuration: ConnectedConfiguration
        let recorder: InteractionRecorder
        let delivery: InteractionDelivery
        let uploader: InteractionFrameDelivery?

        init(configuration: ConnectedConfiguration, captureArea: InteractionRecorder.CaptureArea) {
            self.configuration = configuration
            let transport = ConnectedTransport(configuration: configuration)
            let sender = HostedBatchSender { try await transport.post($0) }
            let delivery = InteractionDelivery(retryPolicy: .untilCancelled) { await sender.send($0) }
            self.delivery = delivery
            let recorder = InteractionRecorder(visualReplay: configuration.visualReplay, captureArea: captureArea,
                                               screenshots: configuration.screenshots) { [weak delivery] event in
                delivery?.enqueue(event)
                // Connected timing checkpoints share the internal section-exit event shape.
                if event.kind == .sectionEntered || event.kind == .sectionLeft {
                    delivery?.flush()
                }
            }
            if configuration.screenshots {
                let uploader = InteractionFrameDelivery { (try? await transport.put($0)) ?? .retry }
                recorder.frames = { [weak uploader] in uploader?.enqueue($0) }
                self.uploader = uploader
            } else {
                uploader = nil
            }
            self.recorder = recorder
        }

        func cancel() {
            recorder.cancel()
            delivery.cancel()
            uploader?.cancel()
        }
    }

    private weak var attachment: AttachmentView?
    private weak var observedWindow: NSWindow?
    private var configuration: ConnectedConfiguration?
    private var session: Session?
    private let captureArea: InteractionRecorder.CaptureArea

    init(captureArea: InteractionRecorder.CaptureArea = .view) {
        self.captureArea = captureArea
    }

    func finish() {
        session?.recorder.finish()
        session?.delivery.flush()
    }

    func mount(_ view: AttachmentView) {
        stop()
        attachment = view
        view.windowChanged = { [weak self] view in
            guard let self, self.attachment === view else { return }
            self.updateSession(window: view.window)
            view.recorder = self.session?.recorder
        }
    }

    func configure(_ view: AttachmentView, configuration: ConnectedConfiguration?, section: String?,
                   catalog: [String], controls: [String], movement: Bool, paused: Bool, frames: [TaggedFrame]) {
        guard attachment === view else { return }
        self.configuration = configuration
        updateSession(window: view.window)
        view.configure(recorder: session?.recorder, section: configuration == nil ? nil : section,
                       catalog: catalog, controls: controls, movement: movement, paused: paused, frames: frames)
    }

    func outcome(_ name: StaticString, configuration: ConnectedConfiguration, section: String) {
        guard let session, session.configuration == configuration, let attachment,
              attachment.section == section, let window = attachment.window, window.attachedSheet == nil,
              !attachment.isHiddenOrHasHiddenAncestor else { return }
        session.recorder.outcome(name)
    }

    func unmount(_ view: AttachmentView) {
        if attachment === view { stop() }
    }

    private func updateSession(window: NSWindow?) {
        let connectedConfiguration = window == nil ? nil : configuration
        guard observedWindow !== window || session?.configuration != connectedConfiguration else { return }
        session?.cancel()
        observedWindow = window
        session = connectedConfiguration.map { Session(configuration: $0, captureArea: captureArea) }
    }

    private func stop() {
        session?.cancel()
        session = nil
        configuration = nil
        observedWindow = nil
        attachment?.windowChanged = nil
        attachment?.recorder = nil
        attachment = nil
    }
}

private struct ConnectedAttachment: NSViewRepresentable {
    let scope: ConnectedScope
    let configuration: ConnectedConfiguration?
    let section: String?
    let catalog: [String]
    let controls: [String]
    let movement: Bool
    let paused: Bool
    let frames: [TaggedFrame]

    func makeCoordinator() -> ConnectedScope { scope }

    func makeNSView(context: Context) -> AttachmentView {
        let view = AttachmentView()
        context.coordinator.mount(view)
        return view
    }

    func updateNSView(_ view: AttachmentView, context: Context) {
        context.coordinator.configure(view, configuration: configuration, section: section, catalog: catalog,
                                      controls: controls, movement: movement, paused: paused, frames: frames)
    }

    static func dismantleNSView(_ view: AttachmentView, coordinator: ConnectedScope) {
        coordinator.unmount(view)
    }
}
