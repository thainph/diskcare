import Accelerate
import AppKit
import SwiftUI

// Ambient motion (aurora drift, ring sweep, shimmer, breathing dots, pulsing borders) without a busy main
// thread: the artwork is drawn once off the main thread into bitmaps (blur included), and the motion is a
// Core Animation animation of a transform or an opacity, run by the render server. Nothing animates unless
// `ambientMotion` is on: the main window turns it on only while it is visible and the app is active, and
// never with Reduce Motion. The popover and the other windows leave it off (static).

extension EnvironmentValues {
    /// Ambient animations may run (window visible, app active, Reduce Motion off).
    // A plain key rather than `@Entry`: builds without the SwiftUI macro plugin (Command Line Tools only).
    var ambientMotion: Bool {
        get { self[AmbientMotionKey.self] }
        set { self[AmbientMotionKey.self] = newValue }
    }
}

private struct AmbientMotionKey: EnvironmentKey {
    static let defaultValue = false
}

/// What an ambient layer does over time.
enum AmbientAnimation: Equatable {
    case none
    /// Full turns, one per `period` seconds.
    case rotate(period: Double)
    /// Opacity between `low` and `high` and back.
    case breathe(low: Float, high: Float, period: Double)
    /// A stripe crossing the layer from left to right, then a pause (`period` includes it).
    case shimmer(period: Double)
    /// Slow translation and zoom back and forth, as fractions of the layer size.
    case drift(dx: CGFloat, dy: CGFloat, scale: CGFloat, period: Double)
    /// A border that grows a little and fades out.
    case pulse(period: Double)
}

/// What an ambient layer shows.
enum AmbientContent: Equatable {
    case image(CGImage)
    /// A filled circle with an optional glow.
    case dot(Color, glow: Bool)
    /// A rounded-rectangle border.
    case border(Color, width: CGFloat, cornerRadius: CGFloat)

    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case let (.image(a), .image(b)): a === b
        case let (.dot(a, ga), .dot(b, gb)): a == b && ga == gb
        case let (.border(a, wa, ra), .border(b, wb, rb)): a == b && wa == wb && ra == rb
        default: false
        }
    }
}

/// One ambient layer. While `ambientMotion` is off (or the page is hidden) it shows its first frame and no
/// animation is attached at all.
struct AmbientLayer: View {
    let content: AmbientContent
    var animation: AmbientAnimation = .none
    /// Stripe width for `.shimmer`, as a fraction of the layer width.
    var stripeFraction: CGFloat = 0.4
    @Environment(\.ambientMotion) private var motion
    @Environment(\.isPageVisible) private var isPageVisible

    var body: some View {
        if SnapshotDebug.directory != nil {
            // `cacheDisplay` does not draw layer-hosting views: the snapshot gets the same first frame in SwiftUI.
            staticFrame
        } else {
            AmbientLayerRepresentable(content: content, animation: animation, stripeFraction: stripeFraction,
                                      active: motion && isPageVisible && animation != .none)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var staticFrame: some View {
        switch content {
        case .image(let image):
            if case .shimmer = animation {
                Color.clear
            } else {
                Image(decorative: image, scale: 1).resizable()
            }
        case .dot(let color, let glow):
            Circle().fill(color).shadow(color: glow ? color : .clear, radius: 4)
        case .border(let color, let width, let radius):
            if case .pulse = animation {
                Color.clear
            } else {
                RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(color, lineWidth: width)
            }
        }
    }
}

private struct AmbientLayerRepresentable: NSViewRepresentable {
    let content: AmbientContent
    let animation: AmbientAnimation
    let stripeFraction: CGFloat
    let active: Bool

    func makeNSView(context: Context) -> AmbientNSView { AmbientNSView() }

    func updateNSView(_ view: AmbientNSView, context: Context) {
        view.configure(content: content, environment: context.environment, animation: animation, stripeFraction: stripeFraction, active: active)
    }
}

/// Layer-hosting view: its layers are composited and animated by the render server.
final class AmbientNSView: NSView {
    private let host = CALayer()
    private let content = CALayer()
    private var animation: AmbientAnimation = .none
    private var stripeFraction: CGFloat = 0.4
    private var active = false
    private var animatedSize: CGSize = .zero

    override init(frame: NSRect) {
        super.init(frame: frame)
        layer = host
        wantsLayer = true
        host.addSublayer(content)
        host.masksToBounds = false
        content.contentsGravity = .resize
        content.actions = ["position": NSNull(), "bounds": NSNull(), "contents": NSNull(), "transform": NSNull(),
                           "opacity": NSNull(), "backgroundColor": NSNull(), "borderColor": NSNull()]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(content kind: AmbientContent, environment: EnvironmentValues, animation: AmbientAnimation, stripeFraction: CGFloat, active: Bool) {
        let scale = window?.backingScaleFactor ?? 2
        content.contentsScale = scale
        switch kind {
        case .image(let image):
            content.contents = image
            content.backgroundColor = nil
            content.borderWidth = 0
            content.shadowOpacity = 0
        case .dot(let color, let glow):
            let cgColor = color.resolve(in: environment).cgColor
            content.contents = nil
            content.backgroundColor = cgColor
            content.borderWidth = 0
            content.shadowColor = cgColor
            content.shadowOpacity = glow ? 1 : 0
            content.shadowRadius = 4
            content.shadowOffset = .zero
        case .border(let color, let width, let radius):
            content.contents = nil
            content.backgroundColor = nil
            content.borderColor = color.resolve(in: environment).cgColor
            content.borderWidth = width
            content.cornerRadius = radius
            content.shadowOpacity = 0
        }
        let changed = animation != self.animation || stripeFraction != self.stripeFraction || active != self.active
        self.animation = animation
        self.stripeFraction = stripeFraction
        self.active = active
        if changed { needsLayout = true; restartAnimation() }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if case .shimmer = animation {
            content.frame = CGRect(x: 0, y: 0, width: bounds.width * stripeFraction, height: bounds.height)
            host.masksToBounds = true
        } else {
            content.frame = bounds
            host.masksToBounds = false
        }
        content.cornerRadius = content.backgroundColor != nil ? min(bounds.width, bounds.height) / 2 : content.cornerRadius
        if content.backgroundColor != nil, content.shadowOpacity > 0 {
            content.shadowPath = CGPath(ellipseIn: content.bounds, transform: nil)
        }
        CATransaction.commit()
        if bounds.size != animatedSize { restartAnimation() }
    }

    private func restartAnimation() {
        content.removeAllAnimations()
        animatedSize = bounds.size
        // First frame when still: the stripe parked outside, the pulse invisible, everything else at rest.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        switch animation {
        case .shimmer: content.opacity = active ? 1 : 0
        case .pulse: content.opacity = 0
        default: content.opacity = 1
        }
        CATransaction.commit()
        guard active, bounds.width > 0 else { return }
        let animation: CAAnimation
        switch self.animation {
        case .none:
            return
        case .rotate(let period):
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            // Clockwise on screen (the view is flipped).
            spin.fromValue = 0
            spin.toValue = -2 * Double.pi
            spin.duration = period
            spin.repeatCount = .infinity
            animation = spin
        case .breathe(let low, let high, let period):
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = low
            fade.toValue = high
            fade.duration = period / 2
            fade.autoreverses = true
            fade.repeatCount = .infinity
            fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            animation = fade
        case .shimmer(let period):
            let stripe = bounds.width * stripeFraction
            let move = CAKeyframeAnimation(keyPath: "position.x")
            move.values = [-1.2 * stripe + stripe / 2, 2.2 * stripe + stripe / 2 + bounds.width - stripe, 2.2 * stripe + stripe / 2 + bounds.width - stripe]
            move.keyTimes = [0, 0.6, 1]
            move.timingFunctions = [CAMediaTimingFunction(name: .easeInEaseOut), CAMediaTimingFunction(name: .linear)]
            move.duration = period
            move.repeatCount = .infinity
            animation = move
        case .drift(let dx, let dy, let scale, let period):
            let drift = CABasicAnimation(keyPath: "transform")
            var to = CATransform3DMakeTranslation(dx * bounds.width, dy * bounds.height, 0)
            to = CATransform3DScale(to, scale, scale, 1)
            drift.fromValue = CATransform3DIdentity
            drift.toValue = to
            drift.duration = period
            drift.autoreverses = true
            drift.repeatCount = .infinity
            drift.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            animation = drift
        case .pulse(let period):
            let grow = CABasicAnimation(keyPath: "transform.scale")
            grow.fromValue = 1
            grow.toValue = 1 + 16 / max(bounds.width, 40)
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.8
            fade.toValue = 0
            let group = CAAnimationGroup()
            group.animations = [grow, fade]
            group.duration = period
            group.repeatCount = .infinity
            group.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animation = group
        }
        // The render server runs it; the app gets no callback per frame.
        content.add(animation, forKey: "ambient")
    }
}

/// A dot that breathes (opacity) while motion is on; static otherwise.
struct BreathingDot: View {
    let color: Color
    var size: CGFloat = 8
    var glow = true

    var body: some View {
        AmbientLayer(content: .dot(color, glow: glow), animation: .breathe(low: 0.55, high: 0.95, period: 4))
            .frame(width: size, height: size)
    }
}

// MARK: Artwork

/// Bitmaps drawn once per size, appearance and data, off the main thread, and cached.
enum AmbientArt {
    struct Key: Hashable, Sendable {
        enum Kind: Hashable, Sendable {
            case aurora(dark: Bool)
            /// The blurred halo behind the ring: one color per segment (ARGB) and its share of the turn.
            case halo(segments: [Segment])
            /// The bright arc that sweeps around the ring.
            case sweep(innerFraction: CGFloat)
            /// The light stripe crossing the quick clean button.
            case stripe
        }

        struct Segment: Hashable, Sendable {
            let rgba: UInt32
            let fraction: Double
        }

        let kind: Kind
        /// Size in pixels.
        let width: Int
        let height: Int
    }

    private final class Cache: @unchecked Sendable {
        let lock = NSLock()
        var images: [Key: CGImage] = [:]
        /// Keys from the oldest drawn to the newest.
        var order: [Key] = []
    }

    private static let cache = Cache()

    /// The cached bitmap, or nil when it has not been drawn yet.
    static func cached(_ key: Key) -> CGImage? {
        cache.lock.withLock { cache.images[key] }
    }

    /// Draws (or returns) the bitmap for `key`, off the main thread.
    static func image(_ key: Key) async -> CGImage? {
        if let image = cached(key) { return image }
        let image = await Task.detached(priority: .utility) { draw(key) }.value
        if let image {
            cache.lock.withLock {
                // Only what is on screen now is needed (window and popover): the oldest bitmaps go first.
                cache.order.removeAll { $0 == key }
                cache.order.append(key)
                cache.images[key] = image
                while cache.order.count > 8 { cache.images[cache.order.removeFirst()] = nil }
            }
        }
        return image
    }

    /// Forgets one bitmap (a view moved on to another size); views still showing it keep their copy.
    static func evict(_ key: Key) {
        cache.lock.withLock {
            cache.images[key] = nil
            cache.order.removeAll { $0 == key }
        }
    }

    /// Forgets every bitmap: the windows that show them are closed.
    static func removeAll() {
        cache.lock.withLock {
            cache.images.removeAll()
            cache.order.removeAll()
        }
    }

    private static func context(_ width: Int, _ height: Int) -> CGContext? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    /// Gaussian blur in place (three box passes), on the CPU: Core Image would load Metal and its shader
    /// caches into the process for one small bitmap, and keep them for good.
    private static func blur(_ context: CGContext, sigma: CGFloat) {
        guard let data = context.data, sigma >= 1 else { return }
        let rowBytes = context.bytesPerRow, height = context.height
        guard let scratch = malloc(rowBytes * height) else { return }
        defer { free(scratch) }
        var a = vImage_Buffer(data: data, height: vImagePixelCount(height), width: vImagePixelCount(context.width), rowBytes: rowBytes)
        var b = vImage_Buffer(data: scratch, height: a.height, width: a.width, rowBytes: rowBytes)
        // Three passes of a box this wide approximate a Gaussian of `sigma`; it must be odd.
        let side = UInt32(2 * sigma.rounded()) | 1
        var clear: [UInt8] = [0, 0, 0, 0]
        vImageBoxConvolve_ARGB8888(&a, &b, nil, 0, 0, side, side, &clear, vImage_Flags(kvImageBackgroundColorFill))
        vImageBoxConvolve_ARGB8888(&b, &a, nil, 0, 0, side, side, &clear, vImage_Flags(kvImageBackgroundColorFill))
        vImageBoxConvolve_ARGB8888(&a, &b, nil, 0, 0, side, side, &clear, vImage_Flags(kvImageBackgroundColorFill))
        memcpy(data, scratch, rowBytes * height)
    }

    private static func color(_ rgba: UInt32) -> CGColor {
        CGColor(srgbRed: CGFloat((rgba >> 24) & 0xFF) / 255, green: CGFloat((rgba >> 16) & 0xFF) / 255,
                blue: CGFloat((rgba >> 8) & 0xFF) / 255, alpha: CGFloat(rgba & 0xFF) / 255)
    }

    private static func draw(_ key: Key) -> CGImage? {
        let width = max(1, key.width), height = max(1, key.height)
        guard let context = context(width, height) else { return nil }
        let size = CGSize(width: width, height: height)
        switch key.kind {
        case .aurora(let dark):
            // Devdy's aurora: soft radial blobs, transparent beyond 70% of their radius.
            let blobs: [(x: CGFloat, y: CGFloat, r: CGFloat, rgba: UInt32)] = dark
                ? [(0.18, 0.12, 0.38, 0x7C6CFF6B), (0.88, 0.08, 0.34, 0x38BDF842), (0.80, 0.95, 0.42, 0xC084FC4D), (0.30, 1.00, 0.36, 0x2DD4BF29)]
                : [(0.12, 0.08, 0.45, 0x4F46E529), (0.92, 0.06, 0.40, 0x38BDF824), (0.78, 0.96, 0.48, 0xA855F71F)]
            for blob in blobs {
                let center = CGPoint(x: blob.x * size.width, y: (1 - blob.y) * size.height)
                let base = color(blob.rgba)
                guard let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [base, base.copy(alpha: 0)!] as CFArray, locations: [0, 0.7]) else { continue }
                context.saveGState()
                context.translateBy(x: center.x, y: center.y)
                context.scaleBy(x: blob.r * size.width, y: blob.r * size.height)
                context.drawRadialGradient(gradient, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: 1, options: [])
                context.restoreGState()
            }
            return context.makeImage()
        case .halo(let segments):
            // Pie slices of the category colors around the center, then a wide Gaussian blur.
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = min(size.width, size.height) / 2 * 0.62
            var start = Double.pi / 2
            for segment in segments where segment.fraction > 0 {
                let end = start - segment.fraction * 2 * .pi
                context.move(to: center)
                context.addArc(center: center, radius: radius, startAngle: start, endAngle: end, clockwise: true)
                context.closePath()
                context.setFillColor(color(segment.rgba))
                context.fillPath()
                start = end
            }
            blur(context, sigma: min(size.width, size.height) * 0.08)
            return context.makeImage()
        case .sweep(let innerFraction):
            // A white arc fading in over 52° and cut off sharply: rotated as a whole, it looks like a sweep.
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let outer = min(size.width, size.height) / 2, inner = outer * innerFraction
            let steps = 52
            for step in 0..<steps {
                // Angles clockwise from 12 o'clock, ending at 352°.
                let from = Double(300 + step) * .pi / 180, to = Double(301 + step) * .pi / 180
                let alpha = 0.35 * Double(step + 1) / Double(steps)
                let a0 = .pi / 2 - from, a1 = .pi / 2 - to
                context.move(to: CGPoint(x: center.x + inner * cos(a0), y: center.y + inner * sin(a0)))
                context.addArc(center: center, radius: outer, startAngle: a0, endAngle: a1, clockwise: true)
                context.addArc(center: center, radius: inner, startAngle: a1, endAngle: a0, clockwise: false)
                context.closePath()
                context.setFillColor(CGColor(gray: 1, alpha: alpha))
                context.fillPath()
            }
            return context.makeImage()
        case .stripe:
            let white = CGColor(gray: 1, alpha: 0.45), clear = CGColor(gray: 1, alpha: 0)
            guard let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [clear, white, clear] as CFArray, locations: [0, 0.5, 1]) else { return nil }
            context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height * 0.18), options: [])
            return context.makeImage()
        }
    }
}

/// Loads an `AmbientArt` bitmap for the view's size and shows it as an ambient layer.
struct AmbientArtLayer: View {
    let kind: AmbientArt.Key.Kind
    var animation: AmbientAnimation = .none
    /// Fraction of the view size drawn (the aurora is drawn small and scaled up: it is all soft gradients).
    var resolution: CGFloat = 1
    var stripeFraction: CGFloat = 0.4
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        GeometryReader { geometry in
            let key = AmbientArt.Key(kind: kind, width: Int((geometry.size.width * displayScale * resolution).rounded()),
                                     height: Int((geometry.size.height * displayScale * resolution).rounded()))
            AmbientArtLoader(key: key, animation: animation, stripeFraction: stripeFraction)
        }
    }
}

private struct AmbientArtLoader: View {
    let key: AmbientArt.Key
    let animation: AmbientAnimation
    let stripeFraction: CGFloat
    @State private var image: CGImage?
    /// The key `image` was drawn for.
    @State private var shown: AmbientArt.Key?

    var body: some View {
        Group {
            if let image = image ?? AmbientArt.cached(key) {
                AmbientLayer(content: .image(image), animation: animation, stripeFraction: stripeFraction)
            } else {
                Color.clear
            }
        }
        .task(id: key) {
            guard key.width > 1, key.height > 1 else { return }
            // Resizes come in bursts: draw once the size settles (the previous bitmap is stretched meanwhile).
            if AmbientArt.cached(key) == nil { try? await Task.sleep(for: .milliseconds(120)) }
            guard !Task.isCancelled, let drawn = await AmbientArt.image(key) else { return }
            // Each resize would otherwise leave a bitmap of the size before it in the cache.
            if let shown, shown != key { AmbientArt.evict(shown) }
            shown = key
            image = drawn
        }
    }
}

/// Whether the window is on screen and the app active: ambient motion runs only then.
struct WindowActivityReader: NSViewRepresentable {
    let onChange: (Bool) -> Void

    func makeNSView(context: Context) -> ActivityView {
        let view = ActivityView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ view: ActivityView, context: Context) {
        view.onChange = onChange
    }

    final class ActivityView: NSView {
        var onChange: ((Bool) -> Void)?
        private var observers: [NSObjectProtocol] = []
        private var last: Bool?

        // Only observes: clicks and drags go to the window (it moves by its background).
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { report(false); return }
            let center = NotificationCenter.default
            let names: [(NSNotification.Name, AnyObject?)] = [
                (NSWindow.didChangeOcclusionStateNotification, window), (NSWindow.didMiniaturizeNotification, window),
                (NSWindow.didDeminiaturizeNotification, window), (NSApplication.didBecomeActiveNotification, nil),
                (NSApplication.didResignActiveNotification, nil), (NSApplication.didHideNotification, nil),
                (NSApplication.didUnhideNotification, nil),
            ]
            for (name, object) in names {
                observers.append(center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.evaluate() }
                })
            }
            evaluate()
        }

        private func evaluate() {
            guard let window else { report(false); return }
            report(window.occlusionState.contains(.visible) && !window.isMiniaturized && NSApp.isActive && !NSApp.isHidden)
        }

        private func report(_ active: Bool) {
            guard active != last else { return }
            last = active
            onChange?(active)
        }
    }
}
