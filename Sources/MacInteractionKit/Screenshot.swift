import AppKit
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

/// A JPEG of the recorder's own surface, rendered in-process after a click or a
/// section change. It never contains another window, the desktop or other apps.
/// Upload `jpeg` with `InteractionBatch.frameRequest(for:server:)`.
public struct InteractionFrame: Sendable {
    /// Lowercase hex SHA-256 of `jpeg`. The frame event carries the same value.
    public let sha256: String
    /// At most 1 MiB and 2880 × 1800 pixels.
    public let jpeg: Data
    /// The JPEG's pixel `[width, height]`.
    public let pixels: [Int]
    /// The `frame` event the recorder also passed to its receive callback.
    public let event: Interaction

    init(sha256: String, jpeg: Data, pixels: [Int], event: Interaction) {
        self.sha256 = sha256
        self.jpeg = jpeg
        self.pixels = pixels
        self.event = event
    }
}

struct Screenshot {
    static let maxBytes = 1_048_576
    static let maxPixels = (width: 2880.0, height: 1800.0)

    let jpeg: Data
    let sha256: String
    let pixels: [Int]
    let viewport: CGSize

    /// Draws the surface's own view hierarchy. No ScreenCaptureKit or window list.
    @MainActor
    init?(surface: NSView, in window: NSWindow) {
        let bounds = surface.bounds
        guard bounds.width >= 1, bounds.height >= 1, bounds.width <= 8192, bounds.height <= 8192,
              surface.window === window else { return nil }
        // A SwiftUI marker draws nothing itself. Render the same region of its hosting view.
        let root = surface is AttachmentView ? LayoutDiscovery.hostingView(of: surface) ?? surface.superview : surface
        guard let root, root.window === window else { return nil }
        let rect = root.convert(bounds, from: surface)
        guard rect.width >= 1, rect.height >= 1, rect.minX.isFinite, rect.minY.isFinite,
              let rep = root.bitmapImageRepForCachingDisplay(in: rect) else { return nil }
        root.cacheDisplay(in: rect, to: rep)
        // Views leave the window background transparent, which JPEG would turn black.
        var fill = CGColor(gray: 1, alpha: 1)
        root.effectiveAppearance.performAsCurrentDrawingAppearance {
            fill = window.backgroundColor.usingColorSpace(.sRGB)?.cgColor ?? fill
        }
        guard let image = rep.cgImage, let (jpeg, pixels) = Self.encode(image, background: fill) else { return nil }
        self.jpeg = jpeg
        self.pixels = pixels
        sha256 = SHA256.hash(data: jpeg).map { String(format: "%02x", $0) }.joined()
        viewport = CGSize(width: ceil(bounds.width), height: ceil(bounds.height))
    }

    /// Downscale to the pixel cap, then lower quality once and shrink until it fits.
    static func encode(_ image: CGImage, background: CGColor) -> (Data, [Int])? {
        var scale = min(1, maxPixels.width / Double(image.width), maxPixels.height / Double(image.height))
        var quality = 0.72
        while true {
            let width = max(1, Int(Double(image.width) * scale))
            let height = max(1, Int(Double(image.height) * scale))
            guard let data = jpeg(image, width: width, height: height, quality: quality, background: background)
            else { return nil }
            if data.count <= maxBytes { return (data, [width, height]) }
            guard width > 1 || height > 1 else { return nil }
            if quality > 0.5 { quality = 0.5 } else { scale *= 0.75 }
        }
    }

    private static func jpeg(_ image: CGImage, width: Int, height: Int, quality: Double,
                             background: CGColor) -> Data? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(rect)
        context.setFillColor(background)
        context.fill(rect)
        context.interpolationQuality = .high
        context.draw(image, in: rect)
        let data = NSMutableData()
        guard let flat = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, flat,
                                   [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}

/// Coalesces triggers within 250 ms, spaces captures by 300 ms and caps a recording at 400 frames.
/// A trigger after the coalescing window gets one follow-up capture so the final state is kept.
struct FramePacing {
    static let limit = 400
    static let window = Duration.milliseconds(250)
    static let spacing = Duration.milliseconds(300)

    private(set) var emitted = 0
    private var last: ContinuousClock.Instant?
    private var pending: (opened: ContinuousClock.Instant, due: ContinuousClock.Instant)?
    private var followUp: ContinuousClock.Instant?

    /// When the pending capture should run, or nil when none is needed.
    var next: ContinuousClock.Instant? {
        guard emitted < Self.limit, let pending else { return nil }
        return last.map { max(pending.due, $0 + Self.spacing) } ?? pending.due
    }

    mutating func request(_ due: ContinuousClock.Instant) {
        guard emitted < Self.limit else { return }
        if let pending {
            if due <= pending.opened + Self.window {
                self.pending?.due = max(pending.due, due)
            } else {
                followUp = max(followUp ?? due, due)
            }
        } else {
            pending = (due, due)
        }
    }

    /// Pass the render time, or nil when the surface was ineligible and nothing was drawn.
    mutating func fired(rendered: ContinuousClock.Instant?, emitted frame: Bool) {
        if let rendered { last = rendered }
        if frame { emitted += 1 }
        pending = followUp.map { ($0, $0) }
        followUp = nil
    }
}
