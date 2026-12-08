import AppKit
import AVFoundation
import CoreMedia
import ImageIO

// Building blocks of the photo & video viewer (MediaViewer.swift): the info model (Drive metadata, ImageIO EXIF,
// AVAsset tracks), the panel that sees keys before any control, the zoomable photo view, the filmstrip, the
// in / out timeline and the shortcut sheet.

// MARK: - Media info

struct MediaInfo {
    var bytes: Int64?
    var width: Int?
    var height: Int?
    var captureDate: Date?
    var make: String?
    var model: String?
    var lens: String?
    var focalLength: Double?
    var aperture: Double?
    var exposure: Double?
    var iso: Int?
    var latitude: Double?
    var longitude: Double?
    var duration: Double?
    var frameRate: Double?
    var codec: String?
    var bitrate: Double?      // bits per second
    var audio: String?
    var isVideo = false

    /// Keep what we have, take the rest from `o`
    mutating func fill(from o: MediaInfo) {
        bytes = bytes ?? o.bytes
        if width == nil || height == nil { width = o.width; height = o.height }
        captureDate = captureDate ?? o.captureDate
        make = make ?? o.make; model = model ?? o.model; lens = lens ?? o.lens
        focalLength = focalLength ?? o.focalLength; aperture = aperture ?? o.aperture
        exposure = exposure ?? o.exposure; iso = iso ?? o.iso
        if latitude == nil || longitude == nil { latitude = o.latitude; longitude = o.longitude }
        duration = duration ?? o.duration; frameRate = frameRate ?? o.frameRate
        codec = codec ?? o.codec; bitrate = bitrate ?? o.bitrate; audio = audio ?? o.audio
        isVideo = isVideo || o.isVideo
    }

    struct Row { let id: String; let key: String; let value: String }

    var camera: String? {
        let mk = (make ?? "").trimmingCharacters(in: .whitespaces), md = (model ?? "").trimmingCharacters(in: .whitespaces)
        if md.isEmpty { return mk.isEmpty ? nil : mk }
        // "Canon" + "Canon EOS R5", "NIKON CORPORATION" + "NIKON Z 6": don't repeat the brand
        let brand = mk.split(separator: " ").first.map { String($0).lowercased() } ?? ""
        if mk.isEmpty || md.lowercased().hasPrefix(brand) { return md }
        return mk + " " + md
    }

    var rows: [Row] {
        var r: [Row] = []
        if let bytes, bytes >= 0 { r.append(Row(id: "size", key: L("大小", "Size"), value: Format.bytes(bytes))) }
        if let w = width, let h = height, w > 0, h > 0 {
            var v = "\(w) × \(h)"
            if !isVideo { v += String(format: "  ·  %.1f MP", Double(w * h) / 1_000_000) }
            r.append(Row(id: "dimensions", key: isVideo ? L("分辨率", "Resolution") : L("尺寸", "Dimensions"), value: v))
        }
        if isVideo {
            if let d = duration, d > 0 { r.append(Row(id: "duration", key: L("时长", "Duration"), value: Self.durationText(d))) }
            if let f = frameRate, f > 0 { r.append(Row(id: "fps", key: L("帧率", "Frame rate"), value: Self.fpsText(f))) }
            if let c = codec { r.append(Row(id: "codec", key: L("编码", "Codec"), value: c)) }
            if let b = bitrate, b > 0 { r.append(Row(id: "bitrate", key: L("码率", "Bitrate"), value: Self.bitrateText(b))) }
            if let a = audio { r.append(Row(id: "audio", key: L("音频", "Audio"), value: a)) }
        }
        if let d = captureDate {
            let f = DateFormatter(); f.locale = Loc.appleLocale; f.dateStyle = .medium; f.timeStyle = .medium
            r.append(Row(id: "date", key: L("拍摄时间", "Captured"), value: f.string(from: d)))
        }
        if let c = camera { r.append(Row(id: "camera", key: L("相机", "Camera"), value: c)) }
        if let l = lens, !l.isEmpty { r.append(Row(id: "lens", key: L("镜头", "Lens"), value: l)) }
        if let f = focalLength, f > 0 { r.append(Row(id: "focal", key: L("焦距", "Focal length"), value: Self.trimmed(f) + " mm")) }
        if let a = aperture, a > 0 { r.append(Row(id: "aperture", key: L("光圈", "Aperture"), value: "ƒ/" + Self.trimmed(a))) }
        if let t = exposure, t > 0 { r.append(Row(id: "shutter", key: L("快门", "Shutter"), value: Self.shutter(t))) }
        if let i = iso, i > 0 { r.append(Row(id: "iso", key: "ISO", value: "ISO \(i)")) }
        if let la = latitude, let lo = longitude, la != 0 || lo != 0 {
            r.append(Row(id: "location", key: L("位置", "Location"),
                         value: String(format: "%.5f° %@, %.5f° %@", abs(la), la >= 0 ? "N" : "S", abs(lo), lo >= 0 ? "E" : "W")))
        }
        return r
    }

    // MARK: Formatting

    static func trimmed(_ v: Double, digits: Int = 1) -> String {
        var s = String(format: "%.\(digits)f", v)
        while s.contains("."), s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s
    }
    static func shutter(_ t: Double) -> String { t < 0.4 ? "1/\(Int((1 / t).rounded())) s" : trimmed(t) + " s" }
    static func fpsText(_ f: Double) -> String { trimmed(f, digits: 3) + " fps" }
    static func bitrateText(_ bps: Double) -> String {
        bps >= 1_000_000 ? String(format: "%.1f Mb/s", bps / 1_000_000) : String(format: "%.0f kb/s", bps / 1000)
    }
    static func durationText(_ s: Double) -> String {
        let t = Int(s.rounded(.down))
        return String(format: "%02d:%02d:%02d.%02d", t / 3600, (t / 60) % 60, t % 60, Int(((s - Double(t)) * 100).rounded(.down)))
    }
    /// EXIF "2024:06:15 14:30:00" (also ISO-like strings; Drive uses the EXIF form)
    static func exifDate(_ s: String?) -> Date? {
        guard let s, s.count >= 19 else { return nil }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = .current
        for fmt in ["yyyy:MM:dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm:ss"] {
            f.dateFormat = fmt
            if let d = f.date(from: String(s.prefix(19))) { return d }
        }
        return nil
    }
    private static func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue ?? (v as? String).flatMap(Double.init) }

    // MARK: Sources

    /// EXIF / TIFF / GPS of a local image (or a downloaded original)
    static func fromImage(url: URL) -> MediaInfo {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return MediaInfo() }
        var m = MediaInfo()
        var w = (p[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue, h = (p[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue
        if let o = (p[kCGImagePropertyOrientation] as? NSNumber)?.intValue, o >= 5 { swap(&w, &h) }   // as shown (EXIF-rotated)
        m.width = w; m.height = h
        let exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let aux = p[kCGImagePropertyExifAuxDictionary] as? [CFString: Any] ?? [:]
        let tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let gps = p[kCGImagePropertyGPSDictionary] as? [CFString: Any] ?? [:]
        m.make = tiff[kCGImagePropertyTIFFMake] as? String
        m.model = tiff[kCGImagePropertyTIFFModel] as? String
        m.lens = (exif[kCGImagePropertyExifLensModel] as? String) ?? (aux[kCGImagePropertyExifAuxLensModel] as? String)
        m.focalLength = num(exif[kCGImagePropertyExifFocalLength])
        m.aperture = num(exif[kCGImagePropertyExifFNumber])
        m.exposure = num(exif[kCGImagePropertyExifExposureTime])
        if let isos = exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber] { m.iso = isos.first?.intValue }
        m.captureDate = exifDate((exif[kCGImagePropertyExifDateTimeOriginal] as? String) ?? (tiff[kCGImagePropertyTIFFDateTime] as? String))
        if let la = num(gps[kCGImagePropertyGPSLatitude]), let lo = num(gps[kCGImagePropertyGPSLongitude]) {
            m.latitude = (gps[kCGImagePropertyGPSLatitudeRef] as? String) == "S" ? -la : la
            m.longitude = (gps[kCGImagePropertyGPSLongitudeRef] as? String) == "W" ? -lo : lo
        }
        return m
    }

    /// Google Drive files.get (imageMediaMetadata / videoMediaMetadata)
    static func fromDrive(_ j: [String: Any]) -> MediaInfo {
        var m = MediaInfo()
        m.bytes = (j["size"] as? String).flatMap(Int64.init)
        if let im = j["imageMediaMetadata"] as? [String: Any] {
            var w = (im["width"] as? NSNumber)?.intValue, h = (im["height"] as? NSNumber)?.intValue
            if let rot = (im["rotation"] as? NSNumber)?.intValue, rot % 2 != 0 { swap(&w, &h) }
            m.width = w; m.height = h
            m.captureDate = exifDate(im["time"] as? String)
            m.make = im["cameraMake"] as? String; m.model = im["cameraModel"] as? String; m.lens = im["lens"] as? String
            m.focalLength = num(im["focalLength"]); m.aperture = num(im["aperture"]); m.exposure = num(im["exposureTime"])
            m.iso = (im["isoSpeed"] as? NSNumber)?.intValue
            if let loc = im["location"] as? [String: Any] { m.latitude = num(loc["latitude"]); m.longitude = num(loc["longitude"]) }
        }
        if let v = j["videoMediaMetadata"] as? [String: Any] {
            m.isVideo = true
            m.width = (v["width"] as? NSNumber)?.intValue; m.height = (v["height"] as? NSNumber)?.intValue
            if let ms = num(v["durationMillis"]) { m.duration = ms / 1000 }
        }
        return m
    }

    /// Tracks of a playable video (works over the local rclone stream too)
    static func fromAsset(_ asset: AVAsset) async -> MediaInfo {
        var m = MediaInfo(); m.isVideo = true
        if let d = try? await asset.load(.duration), d.isNumeric, d.seconds > 0 { m.duration = d.seconds }
        if let v = try? await asset.loadTracks(withMediaType: .video).first {
            if let size = try? await v.load(.naturalSize), let t = try? await v.load(.preferredTransform) {
                let r = CGRect(origin: .zero, size: size).applying(t)
                m.width = Int(abs(r.width).rounded()); m.height = Int(abs(r.height).rounded())
            }
            if let f = try? await v.load(.nominalFrameRate), f > 0 { m.frameRate = Double(f) }
            if let b = try? await v.load(.estimatedDataRate), b > 0 { m.bitrate = Double(b) }
            if let fds = try? await v.load(.formatDescriptions), let fd = fds.first {
                m.codec = codecName(CMFormatDescriptionGetMediaSubType(fd))
            }
        }
        if let a = try? await asset.loadTracks(withMediaType: .audio).first,
           let fds = try? await a.load(.formatDescriptions), let fd = fds.first {
            var s = codecName(CMFormatDescriptionGetMediaSubType(fd))
            if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee {
                s += String(format: "  ·  %@ kHz", trimmed(asbd.mSampleRate / 1000))
                if asbd.mChannelsPerFrame > 0 { s += L("  ·  \(asbd.mChannelsPerFrame) 声道", "  ·  \(asbd.mChannelsPerFrame) ch") }
            }
            m.audio = s
        }
        if let item = try? await asset.load(.creationDate), let d = try? await item.load(.dateValue) { m.captureDate = d }
        return m
    }

    static func fourCC(_ c: FourCharCode) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((c >> UInt32($0)) & 0xff) }
        return String(bytes: bytes, encoding: .macOSRoman)?.trimmingCharacters(in: .whitespaces) ?? "?"
    }
    static func codecName(_ c: FourCharCode) -> String {
        let cc = fourCC(c)
        switch cc {
        case "avc1", "avc3": return "H.264"
        case "hvc1", "hev1": return "HEVC (H.265)"
        case "apch": return "Apple ProRes 422 HQ"
        case "apcn": return "Apple ProRes 422"
        case "apcs": return "Apple ProRes 422 LT"
        case "apco": return "Apple ProRes 422 Proxy"
        case "ap4h": return "Apple ProRes 4444"
        case "ap4x": return "Apple ProRes 4444 XQ"
        case "aprn", "aprh": return "Apple ProRes RAW"
        case "mp4v": return "MPEG-4"
        case "jpeg", "mjpa", "mjpb": return "Motion JPEG"
        case "av01": return "AV1"
        case "vp09": return "VP9"
        case "aac": return "AAC"
        case "lpcm", "sowt", "twos", "in24", "in32", "fl32": return "PCM"
        case ".mp3": return "MP3"
        case "ac-3": return "Dolby Digital"
        case "ec-3": return "Dolby Digital Plus"
        case "alac": return "Apple Lossless"
        case "opus": return "Opus"
        default: return cc.uppercased()
        }
    }
}

/// Timecode HH:MM:SS:FF at the track's frame rate (non-drop-frame numbering for 29.97 etc.)
func frameTimecode(_ seconds: Double, fps: Double) -> String {
    let f = fps > 0 ? fps : 25
    let nominal = max(1, Int(f.rounded()))
    let total = Int((max(0, seconds) * f + 0.001).rounded(.down))
    let s = total / nominal
    return String(format: "%02d:%02d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60, total % nominal)
}

// MARK: - Decoding (off the main thread)

enum ImageDecode {
    struct Result { let image: CGImage; let full: CGSize; let isFull: Bool }

    /// EXIF orientation applied. maxPixel = longest side wanted (nil = full size)
    static func decode(_ url: URL, maxPixel: Int?) -> Result? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        var w = (p?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0, h = (p?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        if let o = (p?[kCGImagePropertyOrientation] as? NSNumber)?.intValue, o >= 5 { swap(&w, &h) }
        let longest = max(w, h)
        if longest == 0 {
            guard let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
            return Result(image: cg, full: CGSize(width: cg.width, height: cg.height), isFull: true)
        }
        let target = min(maxPixel ?? longest, longest)
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: target]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return Result(image: cg, full: CGSize(width: w, height: h), isFull: max(cg.width, cg.height) >= longest - 1)
    }

    /// Quarter turns clockwise (view only: the file is never changed)
    static func rotated(_ cg: CGImage, quarterTurns q0: Int) -> CGImage {
        let q = ((q0 % 4) + 4) % 4
        guard q != 0 else { return cg }
        let w = cg.width, h = cg.height
        let (nw, nh) = q % 2 == 1 ? (h, w) : (w, h)
        guard let ctx = CGContext(data: nil, width: nw, height: nh, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: cg.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                ?? CGContext(data: nil, width: nw, height: nh, bitsPerComponent: 8, bytesPerRow: 0,
                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return cg }
        ctx.interpolationQuality = .high
        ctx.translateBy(x: CGFloat(nw) / 2, y: CGFloat(nh) / 2)
        ctx.rotate(by: -CGFloat(q) * .pi / 2)
        ctx.draw(cg, in: CGRect(x: -CGFloat(w) / 2, y: -CGFloat(h) / 2, width: CGFloat(w), height: CGFloat(h)))
        return ctx.makeImage() ?? cg
    }
}

// MARK: - Panel that sees shortcuts before any control (AVPlayerView would take Space, arrows, J/K/L…)

final class ViewerPanel: NSPanel {
    var onKey: ((NSEvent) -> Bool)?
    override var canBecomeKey: Bool { true }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, !event.modifierFlags.contains(.command), onKey?(event) == true { return }
        super.sendEvent(event)
    }
}

/// ⌘-shortcuts arrive as key equivalents (before the main menu, which owns ⌘S for the sidebar)
final class ViewerRootView: NSView {
    var onKeyEquivalent: ((NSEvent) -> Bool)?
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, event.modifierFlags.contains(.command), onKeyEquivalent?(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }
}

/// Dark chamfered box (overlays on top of photos / video)
final class ViewerChip: NSView {
    var fill = NSColor(white: 0.06, alpha: 0.86) { didSet { needsDisplay = true } }
    var cut: CGFloat = 6
    override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true }
    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { false }
    override func draw(_ dirtyRect: NSRect) {
        fill.setFill(); chamferPath(bounds, cut: cut).fill()
        NSColor(white: 1, alpha: 0.10).setStroke()
        let p = chamferPath(bounds.insetBy(dx: 0.5, dy: 0.5), cut: cut); p.lineWidth = 1; p.stroke()
    }
}

// MARK: - Zoomable photo

/// Keeps the document centred when it is smaller than the visible area
final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var r = super.constrainBoundsRect(proposedBounds)
        guard let doc = documentView else { return r }
        let f = doc.frame
        if r.width > f.width { r.origin.x = (f.width - r.width) / 2 }
        if r.height > f.height { r.origin.y = (f.height - r.height) / 2 }
        return r
    }
}

/// Magnification 1.0 = 100 % = one image pixel per screen pixel. The document is sized from the full original's
/// pixel size, so swapping the 2400 px preview for the original never moves the picture.
final class ZoomImageView: NSScrollView {
    let imageView = NSImageView()
    private(set) var pixelSize: CGSize = .zero
    private(set) var isFit = true
    var onZoom: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        let clip = CenteringClipView(); clip.drawsBackground = false
        contentView = clip
        imageView.imageScaling = .scaleAxesIndependently
        imageView.animates = true
        imageView.frame = NSRect(x: 0, y: 0, width: 1, height: 1)
        documentView = imageView
        drawsBackground = false
        hasHorizontalScroller = true; hasVerticalScroller = true; autohidesScrollers = true; scrollerStyle = .overlay
        allowsMagnification = true; minMagnification = 0.01; maxMagnification = 16
        NotificationCenter.default.addObserver(self, selector: #selector(liveMagnifyEnded), name: NSScrollView.didEndLiveMagnifyNotification, object: self)
        // A pinch takes over from "fit" right away (layout() would otherwise snap back to fit mid-gesture)
        NotificationCenter.default.addObserver(self, selector: #selector(liveMagnifyStarted), name: NSScrollView.willStartLiveMagnifyNotification, object: self)
        let dbl = NSClickGestureRecognizer(target: self, action: #selector(doubleClicked(_:)))
        dbl.numberOfClicksRequired = 2
        addGestureRecognizer(dbl)
    }
    required init?(coder: NSCoder) { fatalError() }

    private var deviceScale: CGFloat { window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2 }
    var docSize: CGSize { CGSize(width: max(1, pixelSize.width / deviceScale), height: max(1, pixelSize.height / deviceScale)) }
    var fitMagnification: CGFloat {
        let c = contentView.frame.size, d = docSize
        guard c.width > 1, c.height > 1 else { return 1 }
        return min(c.width / d.width, c.height / d.height)
    }
    var percent: Int { Int((magnification * 100).rounded()) }

    func setImage(_ img: NSImage?, pixelSize px: CGSize, keepZoom: Bool) {
        imageView.image = img
        if keepZoom && px == pixelSize { return }
        pixelSize = px
        magnification = 1
        imageView.frame = NSRect(origin: .zero, size: docSize)
        fit()
    }
    func clear() { imageView.image = nil }

    func fit() {
        isFit = true
        let m = fitMagnification
        updateLimits(m)
        magnification = m
        onZoom?()
    }
    private func updateLimits(_ fit: CGFloat) { minMagnification = min(fit, 1) * 0.5; maxMagnification = max(fit * 2, 8) }

    func zoom(by factor: CGFloat) { setZoom(magnification * factor, at: nil) }
    func setZoom(_ m: CGFloat, at point: NSPoint?) {
        let f = fitMagnification
        updateLimits(f)
        let m2 = max(minMagnification, min(maxMagnification, m))
        let c = point ?? NSPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
        setMagnification(m2, centeredAt: c)
        isFit = abs(m2 - f) < 0.005
        onZoom?()
    }
    func toggleFitActual(at point: NSPoint?) {
        if isFit || abs(magnification - fitMagnification) < 0.01 { setZoom(1, at: point) } else { fit() }
    }
    @objc private func doubleClicked(_ g: NSClickGestureRecognizer) { toggleFitActual(at: g.location(in: contentView)) }
    @objc private func liveMagnifyStarted() { isFit = false }
    @objc private func liveMagnifyEnded() { isFit = abs(magnification - fitMagnification) < 0.01; onZoom?() }

    override func layout() {
        super.layout()
        guard isFit, pixelSize != .zero else { return }
        let m = fitMagnification
        if abs(m - magnification) > 0.0001 { updateLimits(m); magnification = m; onZoom?() }
    }
}

// MARK: - Filmstrip (draws only the visible cells; thumbnails are asked for as cells come into view)

/// Vertical wheel scrolls sideways (most mice only have a vertical wheel)
final class HorizontalScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX), let doc = documentView {
            var o = contentView.bounds.origin
            o.x = max(0, min(doc.frame.width - contentView.bounds.width, o.x - event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 12)))
            contentView.scroll(to: o); reflectScrolledClipView(contentView)
            return
        }
        super.scrollWheel(with: event)
    }
}

final class FilmstripView: NSView {
    static let cell = NSSize(width: 84, height: 56), gap: CGFloat = 6, pad: CGFloat = 10, height: CGFloat = 72
    var count = 0 { didSet { frame.size = NSSize(width: contentWidth, height: Self.height); needsDisplay = true } }
    var current = -1 { didSet { if oldValue != current { needsDisplay = true } } }
    var thumb: (Int) -> NSImage? = { _ in nil }
    var placeholder: (Int) -> NSImage? = { _ in nil }
    var isVideo: (Int) -> Bool = { _ in false }
    var onPick: ((Int) -> Void)?

    override var isFlipped: Bool { true }
    var contentWidth: CGFloat { Self.pad * 2 + CGFloat(count) * (Self.cell.width + Self.gap) - (count > 0 ? Self.gap : 0) }
    func rect(_ i: Int) -> NSRect {
        NSRect(x: Self.pad + CGFloat(i) * (Self.cell.width + Self.gap), y: (Self.height - Self.cell.height) / 2,
               width: Self.cell.width, height: Self.cell.height)
    }
    func index(at p: NSPoint) -> Int? {
        let i = Int(floor((p.x - Self.pad) / (Self.cell.width + Self.gap)))
        guard i >= 0, i < count, rect(i).contains(p) else { return nil }
        return i
    }

    override func draw(_ dirtyRect: NSRect) {
        guard count > 0 else { return }
        let pitch = Self.cell.width + Self.gap
        let first = max(0, Int(floor((dirtyRect.minX - Self.pad) / pitch)))
        let last = min(count - 1, Int(floor((dirtyRect.maxX - Self.pad) / pitch)))
        guard first <= last else { return }
        for i in first...last {
            let r = rect(i)
            let clip = chamferPath(r, cut: 5)
            NSGraphicsContext.saveGraphicsState()
            clip.addClip()
            NSColor(white: 0.14, alpha: 1).setFill(); r.fill()
            if let img = thumb(i) {
                // aspect fill
                let s = img.size
                if s.width > 0, s.height > 0 {
                    let k = max(r.width / s.width, r.height / s.height)
                    let d = NSRect(x: r.midX - s.width * k / 2, y: r.midY - s.height * k / 2, width: s.width * k, height: s.height * k)
                    img.draw(in: d, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high])
                }
            } else if let icon = placeholder(i) {
                let d = NSRect(x: r.midX - 16, y: r.midY - 16, width: 32, height: 32)
                icon.draw(in: d, from: .zero, operation: .sourceOver, fraction: 0.85, respectFlipped: true, hints: nil)
            }
            if isVideo(i), let play = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 9, weight: .bold)) {
                let b = NSRect(x: r.minX + 4, y: r.maxY - 17, width: 14, height: 13)
                NSColor(white: 0, alpha: 0.55).setFill(); chamferPath(b, cut: 3).fill()
                let tinted = play.copy() as! NSImage
                tinted.lockFocus(); NSColor.white.set(); NSRect(origin: .zero, size: tinted.size).fill(using: .sourceAtop); tinted.unlockFocus()
                tinted.draw(in: NSRect(x: b.midX - tinted.size.width / 2, y: b.midY - tinted.size.height / 2, width: tinted.size.width, height: tinted.size.height),
                            from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
            if i != current { NSColor(white: 0, alpha: 0.38).setFill(); r.fill() }
            NSGraphicsContext.restoreGraphicsState()
            if i == current {
                Theme.accent.setStroke()
                let p = chamferPath(r.insetBy(dx: 1, dy: 1), cut: 5); p.lineWidth = 2; p.stroke()
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        if let i = index(at: convert(event.locationInWindow, from: nil)) { onPick?(i) }
    }
    func scrollCurrentIntoView() {
        guard current >= 0, current < count else { return }
        scrollToVisible(rect(current).insetBy(dx: -(Self.cell.width + Self.gap) * 1.5, dy: 0))
    }
}

// MARK: - Timeline with in / out range

final class TimelineBar: NSView {
    var duration: Double = 0 { didSet { needsDisplay = true } }
    var time: Double = 0 { didSet { if abs(oldValue - time) > 0.0005 { needsDisplay = true } } }
    var inPoint: Double? { didSet { needsDisplay = true } }
    var outPoint: Double? { didSet { needsDisplay = true } }
    var onSeek: ((Double) -> Void)?
    private let inset: CGFloat = 7

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 20) }
    private func x(_ t: Double) -> CGFloat {
        let w = bounds.width - inset * 2
        return inset + (duration > 0 ? CGFloat(min(max(t / duration, 0), 1)) * w : 0)
    }
    override func draw(_ dirtyRect: NSRect) {
        let mid = bounds.midY
        NSColor(white: 1, alpha: 0.14).setFill()
        NSRect(x: inset, y: mid - 1.5, width: bounds.width - inset * 2, height: 3).fill()
        Theme.accent.withAlphaComponent(0.5).setFill()
        NSRect(x: inset, y: mid - 1.5, width: max(0, x(time) - inset), height: 3).fill()
        if inPoint != nil || outPoint != nil {
            let a = x(inPoint ?? 0), b = x(outPoint ?? duration)
            Theme.accent.withAlphaComponent(0.26).setFill()
            NSRect(x: a, y: mid - 5, width: max(1, b - a), height: 10).fill()
            Theme.accent.setFill()
            if inPoint != nil {   // [
                NSRect(x: a - 1, y: mid - 8, width: 2, height: 16).fill()
                NSRect(x: a - 1, y: mid - 8, width: 5, height: 2).fill(); NSRect(x: a - 1, y: mid + 6, width: 5, height: 2).fill()
            }
            if outPoint != nil {  // ]
                NSRect(x: b - 1, y: mid - 8, width: 2, height: 16).fill()
                NSRect(x: b - 4, y: mid - 8, width: 5, height: 2).fill(); NSRect(x: b - 4, y: mid + 6, width: 5, height: 2).fill()
            }
        }
        NSColor.white.setFill()
        chamferPath(NSRect(x: x(time) - 1.5, y: mid - 7, width: 3, height: 14), cut: 1).fill()
    }
    override func mouseDown(with event: NSEvent) { seek(event) }
    override func mouseDragged(with event: NSEvent) { seek(event) }
    private func seek(_ event: NSEvent) {
        guard duration > 0 else { return }
        let p = convert(event.locationInWindow, from: nil)
        let f = (p.x - inset) / max(1, bounds.width - inset * 2)
        onSeek?(Double(min(max(f, 0), 1)) * duration)
    }
}

// MARK: - Shortcut sheet ("?")

@MainActor func viewerShortcutSheet() -> NSView {
    func section(_ title: String, _ rows: [(String, String)]) -> NSStackView {
        var views: [NSView] = [osdLabel(title, color: Theme.accent, size: 10.5)]
        for (k, d) in rows {
            let key = NSTextField(labelWithString: k)
            key.font = Typo.osd(11.5, .semibold); key.textColor = .labelColor
            key.widthAnchor.constraint(equalToConstant: 92).isActive = true
            let desc = makeLabel(d, size: 12, color: .secondaryLabelColor)
            views.append(hstack([key, desc], spacing: 10))
        }
        let s = vstack(views, spacing: 7)
        s.setCustomSpacing(10, after: views[0])
        return s
    }
    let photos = section(L("照片", "Photos"), [
        ("← →  ↑ ↓", L("上一个 / 下一个文件", "Previous / next file")),
        ("⌘+  ⌘−  ⌘0", L("放大 / 缩小 / 适合窗口", "Zoom in / out / fit")),
        (L("双击", "Dbl-click"), L("适合窗口 ↔ 100%", "Fit ↔ 100%")),
        ("R  ⇧R", L("向右 / 向左旋转（只是查看）", "Rotate right / left (view only)")),
        ("P", L("幻灯片（每张 3 秒）", "Slideshow (3 s each)")),
        ("I", L("信息面板", "Info panel")),
    ])
    let videos = section(L("视频", "Videos"), [
        ("K", L("播放 / 暂停", "Play / pause")),
        ("L", L("正向播放，再按 2× → 4×", "Play forward, again 2× → 4×")),
        ("J", L("倒放（不支持时后退 5 秒）", "Reverse (or back 5 s)")),
        ("← →", L("暂停时 1 帧，播放时 5 秒", "1 frame paused · 5 s playing")),
        ("⇧← ⇧→", L("后退 / 前进 10 秒", "Back / forward 10 s")),
        ("↑ ↓", L("上一个 / 下一个文件", "Previous / next file")),
        ("I  O  X", L("设入点 / 出点 / 清除", "Set in / out · clear")),
        ("⌘E", L("导出入点到出点的片段", "Export the in–out clip")),
        ("⌘S", L("把当前画面存成 JPEG", "Save the frame as JPEG")),
        ("⌘I", L("信息面板", "Info panel")),
    ])
    let general = section(L("通用", "Everywhere"), [
        ("T", L("胶片条（缩略图）", "Filmstrip")),
        ("S", L("加星标（Google Drive）", "Star (Google Drive)")),
        ("F", L("全屏", "Full screen")),
        (L("空格", "Space"), L("关闭", "Close")),
        ("Esc", L("退出全屏 / 关闭", "Leave full screen / close")),
        ("?", L("显示 / 隐藏这张表", "Show / hide this sheet")),
    ])
    let cols = hstack([vstack([photos, general], spacing: 18), videos], spacing: 34, alignment: .top)
    let chip = ViewerChip()
    chip.fill = NSColor(white: 0.05, alpha: 0.965); chip.cut = 10
    cols.translatesAutoresizingMaskIntoConstraints = false
    chip.addSubview(cols)
    NSLayoutConstraint.activate([
        cols.topAnchor.constraint(equalTo: chip.topAnchor, constant: 20), cols.bottomAnchor.constraint(equalTo: chip.bottomAnchor, constant: -20),
        cols.leadingAnchor.constraint(equalTo: chip.leadingAnchor, constant: 24), cols.trailingAnchor.constraint(equalTo: chip.trailingAnchor, constant: -24),
    ])
    return chip
}
