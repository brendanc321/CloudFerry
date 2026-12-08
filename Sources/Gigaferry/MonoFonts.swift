import AppKit
import ObjectiveC

// SF Mono and monospaced-digit system fonts, made once per size + weight and kept for the life of the app.
// Every monospaced font in the app comes from here (Typo.osd / Typo.metric / Typo.number / Theme.mono);
// Scripts/build_app.sh refuses to build when the AppKit factories are called anywhere else.
//
// Why (1.7.1): +[NSFont monospacedSystemFontOfSize:weight:] and the digits variant sometimes return nil when the
// same typeface is being torn down on CoreText's background release queue at that moment (seen on macOS 27). Swift
// imports both as non-optional, so the nil went straight into text attributes and CoreText threw while copying them
// ("attempt to insert nil object"). The welcome tour, which made new fonts on every draw, crashed in about 1 of 8
// snapshot runs; the Log page, which made new fonts for every line, was exposed the same way.
// Fonts kept here are never torn down, so that race can't start; creation checks the factory's result honestly,
// retries, and otherwise hands out a fallback, so a nil from the factory never reaches the caller.
enum MonoFonts {
    enum Kind: Hashable { case mono, digits }
    private struct Key: Hashable { let size: CGFloat; let weight: CGFloat; let kind: Kind }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var kept: [Key: NSFont] = [:]
    /// Keys whose creation failed recently: they get the fallback without another round of retries for a second
    nonisolated(unsafe) private static var failedAt: [Key: Date] = [:]

    static func font(_ size: CGFloat, _ weight: NSFont.Weight, _ kind: Kind) -> NSFont {
        let size = normalized(size)
        let key = Key(size: size, weight: weight.rawValue, kind: kind)
        lock.lock(); defer { lock.unlock() }
        if let f = kept[key] { return f }
        if let t = failedAt[key], Date().timeIntervalSince(t) < 1 { return fallback(size, weight, kind) }
        if let f = make(size, weight, kind) { kept[key] = f; failedAt[key] = nil; return f }
        failedAt[key] = Date()
        return fallback(size, weight, kind)   // not kept: a later call tries for the real font again
    }

    /// Sizes in the app are literals; quarter points keep the number of kept fonts small whatever a caller passes
    static func normalized(_ size: CGFloat) -> CGFloat {
        size.isFinite && size > 0 ? max(1, (size * 4).rounded() / 4) : 12
    }

    typealias Factory = (CGFloat, NSFont.Weight, Kind) -> NSFont?

    /// Make sure NSFont's class setup has run: the call below goes straight to the method, not through a message send
    private static let fontClassReady: Bool = { _ = NSFont.systemFontSize; return true }()

    /// The AppKit factory, called through its implementation so the result is a real optional
    /// (on the normal Swift call a nil check would be optimised away, because the import promises non-nil)
    static let appKit: Factory = { size, weight, kind in
        _ = fontClassReady
        let sel = kind == .mono ? #selector(NSFont.monospacedSystemFont(ofSize:weight:))
                                : #selector(NSFont.monospacedDigitSystemFont(ofSize:weight:))
        guard let m = class_getClassMethod(NSFont.self, sel) else { return nil }
        typealias Fn = @convention(c) (AnyClass, Selector, CGFloat, CGFloat) -> Unmanaged<NSFont>?
        let fn = unsafeBitCast(method_getImplementation(m), to: Fn.self)
        return fn(NSFont.self, sel, size, weight.rawValue)?.takeUnretainedValue()
    }

    /// A few quick tries: the teardown a nil collides with is over within microseconds
    static func make(_ size: CGFloat, _ weight: NSFont.Weight, _ kind: Kind,
                     factory: Factory = appKit, attempts: Int = 5) -> NSFont? {
        for i in 0..<attempts {
            if let f = factory(size, weight, kind) { return f }
            if i + 1 < attempts { usleep(500) }
        }
        return nil
    }

    /// Closest stand-in: proportional system text for digit labels (as wide as before, same weight); Menlo for code
    static func fallback(_ size: CGFloat, _ weight: NSFont.Weight, _ kind: Kind) -> NSFont {
        if kind == .mono, let f = NSFont.userFixedPitchFont(ofSize: size) { return f }
        return NSFont.systemFont(ofSize: size, weight: weight)
    }

    /// For the self-test: how many fonts are kept
    static var keptCount: Int { lock.lock(); defer { lock.unlock() }; return kept.count }
}
