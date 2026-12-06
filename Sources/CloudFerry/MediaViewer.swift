import AppKit
import AVKit
import AVFoundation
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

// MARK: - 快速预览：照片 / 视频查看器（v1.5）
//
// Photos: the Drive thumbnail (2400 px) shows at once; zooming past "fit" or "Original" fetches the full original
// (through the local rclone, ≤ 300 MB, cached) and swaps it in without moving the picture. Pinch, ⌘+ ⌘− ⌘0,
// double-click fit ↔ 100 %, filmstrip (T), info panel (I), slideshow (P), rotate (R / ⇧R, view only),
// star (S, Google Drive), full screen (F).
// Videos: streamed through the local rclone (Range requests) with the poster fallback for formats macOS can't
// play; J / K / L, frame stepping, in / out points, clip export (⌘E), frame grab (⌘S), speed, loop, timecode.
// "?" shows every shortcut. Space closes, like Finder's Quick Look.

private enum ViewerKeys {
    static let film = "cf.viewerFilmstrip"
    static let info = "cf.viewerInfo"
    static let volume = "cf.viewerVolume"
    static let muted = "cf.viewerMuted"
    static let loop = "cf.viewerLoop"
}

// MARK: - Google Drive calls used by the viewer

extension QueueEngine {
    fileprivate static func viewerQ(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? s
    }

    /// files.get with the photo / video metadata and the star (supportsAllDrives: works in shared drives too)
    func driveMediaDetails(remote: String, fileID: String) async -> [String: Any]? {
        let url = "https://www.googleapis.com/drive/v3/files/\(fileID)?supportsAllDrives=true&fields="
            + Self.viewerQ("id,size,starred,mimeType,imageMediaMetadata,videoMediaMetadata")
        guard let (code, data) = await driveRequest(remote: remote, "GET", url), code == 200 else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Star / unstar. Returns the new state, nil when Drive refused
    func driveSetStarred(remote: String, fileID: String, starred: Bool) async -> Bool? {
        let url = "https://www.googleapis.com/drive/v3/files/\(fileID)?supportsAllDrives=true&fields=starred"
        guard let (code, data) = await driveRequest(remote: remote, "PATCH", url, json: ["starred": starred]), code == 200,
              let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return j["starred"] as? Bool
    }
}

// MARK: - Viewer

@MainActor
final class PreviewController: NSObject, NSWindowDelegate {
    static let shared = PreviewController()
    /// Camera / container formats AVFoundation can't play: go straight to the poster view
    static let unplayable: Set<String> = ["mxf", "braw", "r3d", "crm", "mkv", "avi"]
    static let previewPx = 2400
    static let maxOriginalBytes: Int64 = 300_000_000

    // Window
    private var panel: ViewerPanel?
    private var rootView: ViewerRootView?
    private var bar: NSStackView?
    private let titleLabel = makeLabel("", size: 13, weight: .semibold)
    private let detailLabel = makeLabel("", size: 11.5, color: .secondaryLabelColor)
    // Stage
    private let stage = NSView()
    private let zoomView = ZoomImageView()
    private let playerView = AVPlayerView()
    private let iconView = NSImageView()
    private let spinner = NSProgressIndicator()
    // Poster fallback
    private let fallback = NSStackView()
    private let fbImage = NSImageView()
    private let fbNote = makeLabel("", size: 11.5, color: .tertiaryLabelColor)
    private let fbButtons = NSStackView()
    // Shown under the spinner when a video takes long to start (big file, slow link): the player keeps trying
    private let slowBox = NSStackView()
    private let slowNote = makeLabel("", size: 11.5, color: .secondaryLabelColor)
    private let slowButtons = NSStackView()
    private let toastChip = ViewerChip()
    private let toastLabel = makeLabel("", size: 12, weight: .medium)
    private lazy var toastCancel = CFButton(L("取消", "Cancel"), style: .plain, size: .small) { [weak self] in self?.cancelExport() }
    private var toastToken = 0
    private var overlay: NSView?
    // Top-bar tools
    private let zoomLabel = NSTextField(labelWithString: "")
    private var photoTools = NSStackView()
    private lazy var originalButton = CFButton(L("原图", "Original"), style: .secondary, size: .small, symbol: "arrow.down.circle") { [weak self] in self?.originalTapped() }
    private lazy var rotateButton = CFButton("", style: .icon, symbol: "rotate.right") { [weak self] in self?.rotate(1) }
    private lazy var slideButton = CFButton("", style: .icon, symbol: "play.rectangle") { [weak self] in self?.toggleSlideshow() }
    private lazy var starButton = CFButton("", style: .icon, symbol: "star") { [weak self] in self?.toggleStar() }
    private lazy var filmButton = CFButton("", style: .icon, symbol: "film") { [weak self] in self?.toggleFilm() }
    private lazy var infoButton = CFButton("", style: .icon, symbol: "info.circle") { [weak self] in self?.toggleInfo() }
    private lazy var fullButton = CFButton("", style: .icon, symbol: "arrow.up.left.and.arrow.down.right") { [weak self] in self?.panel?.toggleFullScreen(nil) }
    private lazy var helpButton = CFButton("", style: .icon, symbol: "questionmark.circle") { [weak self] in self?.toggleOverlay() }
    // Info panel
    private let infoPane = NSView()
    private let infoScroll = NSScrollView()
    private let infoStack = NSStackView()
    private var infoW: NSLayoutConstraint?
    // Video bar
    private let videoBar = NSView()
    private var videoH: NSLayoutConstraint?
    private let timeline = TimelineBar()
    private let timecodeLabel = NSTextField(labelWithString: "")
    private let inOutLabel = NSTextField(labelWithString: "")
    private let speedPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let loopCheck = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    // Filmstrip
    private let filmScroll = HorizontalScrollView()
    private let film = FilmstripView()
    private var filmH: NSLayoutConstraint?

    // What's shown
    private var engine: QueueEngine?
    private var root: BrowseRoot?
    private var items: [RemoteEntry] = []
    private var meta: [String: DriveFileMeta] = [:]
    private var index = 0
    private var loadToken = 0
    private var media: [Int] = []            // indices of the photos / videos in `items` (the filmstrip)
    private var filmRequested = Set<String>()
    // Photo state
    private var baseImage: CGImage?          // decoded preview or original, unrotated
    private var fullPixel: CGSize = .zero    // the original's pixel size (as shown, EXIF-rotated)
    private var showingOriginal = false
    private var originalLoading = false
    private var originalFraction: Double = 0
    private var originalTask: URLSessionDownloadTask?
    private var progressObs: NSKeyValueObservation?
    private var localFile: URL?
    private var rotation = 0                 // quarter turns clockwise, view only
    // Video state
    private var watch: Timer?
    private var failObserver: NSObjectProtocol?
    private var endObserver: NSObjectProtocol?
    private var timeObserver: (player: AVPlayer, token: Any)?
    private var volumeObs: [NSKeyValueObservation] = []
    private var videoStarted: Date?
    private var fps: Double = 0
    private var inPoint: Double?
    private var outPoint: Double?
    private var playSpeed: Float = 1
    private var lastRate: Float = 1
    private var exporting = false
    private var exportSession: AVAssetExportSession?
    private var exportCancelled = false
    // Info / star / slideshow
    private var info = MediaInfo()
    private var starred: Bool?
    private var slideTimer: Timer?
    private var pendingClose = false
    private var fullScreenMoving = false     // between will/did enter/exit full screen
    // Test hooks
    var testExportDir: URL?
    var testForceStream = false
    private(set) var testLastExport: URL?
    private(set) var testLastExportError: String?
    private(set) var testLastFrame: URL?
    private(set) var testProgressMax: Double = 0
    var testFreeSpace: Int64?                // pretend the export disk has this much room

    var isVisible: Bool { panel?.isVisible ?? false }

    func show(engine: QueueEngine, root: BrowseRoot, items: [RemoteEntry], index: Int, meta: [String: DriveFileMeta]) {
        if self.root != root || self.items.map(\.path) != items.map(\.path) { filmRequested.removeAll() }
        self.engine = engine; self.root = root; self.items = items; self.index = index; self.meta = meta
        media = items.indices.filter { items[$0].isImage || items[$0].isVideo }
        if panel == nil { build() }
        panel?.makeKeyAndOrderFront(nil)
        updateBarInset()
        film.count = media.count
        applyFilm(); applyInfo()
        load()
    }
    /// 预览开着时，选中别的文件就跟着切换（和访达的空格预览一样）
    func follow(_ e: RemoteEntry?) {
        guard isVisible, let e, !e.isDir, let i = items.firstIndex(where: { $0.path == e.path }), i != index else { return }
        index = i; load()
    }
    func close() {
        stopSlideshow(); stopVideo(); cancelOriginal(); cancelExport(); hideOverlay()
        guard let p = panel else { return }
        if p.styleMask.contains(.fullScreen) { pendingClose = true; p.toggleFullScreen(nil); return }
        p.orderOut(nil)
    }

    // MARK: Layout

    private func build() {
        let p = ViewerPanel(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 680),
                            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                            backing: .buffered, defer: false)
        p.contentMinSize = NSSize(width: 640, height: 440)
        p.titlebarAppearsTransparent = true; p.titleVisibility = .hidden
        p.isFloatingPanel = true; p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.fullScreenPrimary]
        p.appearance = NSAppearance(named: .darkAqua)
        p.backgroundColor = NSColor(white: 0.07, alpha: 1)
        p.delegate = self
        p.onKey = { [weak self] ev in self?.handleKey(ev) ?? false }
        let v = ViewerRootView()
        v.onKeyEquivalent = { [weak self] ev in self?.handleKey(ev) ?? false }
        rootView = v

        // Top bar: ‹ › name · details ……… tools
        let prev = CFButton("", style: .icon, symbol: "chevron.left") { [weak self] in self?.step(-1) }
        let next = CFButton("", style: .icon, symbol: "chevron.right") { [weak self] in self?.step(1) }
        prev.toolTip = L("上一个（←）", "Previous (←)"); next.toolTip = L("下一个（→）", "Next (→)")
        titleLabel.lineBreakMode = .byTruncatingMiddle
        detailLabel.lineBreakMode = .byTruncatingTail
        for l in [titleLabel, detailLabel] { l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        let titleCol = vstack([titleLabel, detailLabel], spacing: 2)
        titleCol.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        zoomLabel.font = Typo.osd(10.5, .semibold); zoomLabel.textColor = .secondaryLabelColor; zoomLabel.alignment = .right
        zoomLabel.widthAnchor.constraint(equalToConstant: 72).isActive = true
        rotateButton.toolTip = L("旋转（R / ⇧R，只是查看，不改文件）", "Rotate (R / ⇧R, view only)")
        originalButton.toolTip = L("加载原图（放大时会自动加载）", "Load the full original (also loads when you zoom in)")
        photoTools = hstack([zoomLabel, originalButton, rotateButton], spacing: 6)
        slideButton.toolTip = L("幻灯片（P）", "Slideshow (P)")
        starButton.toolTip = L("加星标（S）", "Star (S)")
        filmButton.toolTip = L("胶片条（T）", "Filmstrip (T)")
        infoButton.toolTip = L("信息（I / ⌘I）", "Info (I / ⌘I)")
        fullButton.toolTip = L("全屏（F）", "Full screen (F)")
        helpButton.toolTip = L("快捷键（?）", "Shortcuts (?)")
        let tools = hstack([photoTools, slideButton, starButton, filmButton, infoButton, fullButton, helpButton], spacing: 4)
        let bar = hstack([prev, next, titleCol, flexibleSpacer(), tools], spacing: 8)
        bar.edgeInsets = NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 12)
        self.bar = bar

        buildStage()
        buildInfoPane()
        buildVideoBar()
        buildFilmstrip()

        for x in [bar, stage, infoPane, videoBar, filmScroll] as [NSView] { x.translatesAutoresizingMaskIntoConstraints = false; v.addSubview(x) }
        let iw = infoPane.widthAnchor.constraint(equalToConstant: 0)
        let vh = videoBar.heightAnchor.constraint(equalToConstant: 0)
        let fh = filmScroll.heightAnchor.constraint(equalToConstant: 0)
        infoW = iw; videoH = vh; filmH = fh
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: v.topAnchor, constant: 6), bar.heightAnchor.constraint(equalToConstant: 40),
            bar.leadingAnchor.constraint(equalTo: v.leadingAnchor), bar.trailingAnchor.constraint(equalTo: v.trailingAnchor),
            stage.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 4), stage.leadingAnchor.constraint(equalTo: v.leadingAnchor),
            stage.trailingAnchor.constraint(equalTo: infoPane.leadingAnchor), stage.bottomAnchor.constraint(equalTo: videoBar.topAnchor),
            infoPane.topAnchor.constraint(equalTo: stage.topAnchor), infoPane.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
            infoPane.trailingAnchor.constraint(equalTo: v.trailingAnchor), iw,
            videoBar.leadingAnchor.constraint(equalTo: v.leadingAnchor), videoBar.trailingAnchor.constraint(equalTo: v.trailingAnchor),
            videoBar.bottomAnchor.constraint(equalTo: filmScroll.topAnchor), vh,
            filmScroll.leadingAnchor.constraint(equalTo: v.leadingAnchor), filmScroll.trailingAnchor.constraint(equalTo: v.trailingAnchor),
            filmScroll.bottomAnchor.constraint(equalTo: v.bottomAnchor), fh,
        ])
        p.contentView = v
        p.center()
        panel = p
        videoBar.isHidden = true
    }

    private func buildStage() {
        if #available(macOS 14.0, *) { stage.clipsToBounds = true }
        zoomView.onZoom = { [weak self] in self?.zoomChanged() }
        playerView.controlsStyle = .floating
        playerView.showsFullScreenToggleButton = false    // F = the whole viewer full screen
        iconView.imageScaling = .scaleProportionallyUpOrDown
        spinner.style = .spinning; spinner.isDisplayedWhenStopped = false

        // Poster + why + actions for videos that can't play here
        fbImage.imageScaling = .scaleProportionallyUpOrDown
        fbImage.translatesAutoresizingMaskIntoConstraints = false
        fbNote.alignment = .center; fbNote.lineBreakMode = .byWordWrapping; fbNote.cell?.wraps = true
        fbNote.maximumNumberOfLines = 3; fbNote.preferredMaxLayoutWidth = 520
        fbButtons.orientation = .horizontal; fbButtons.spacing = 8
        // Hug the buttons so the centred column keeps them centred (otherwise they sit at the stack's leading edge)
        fbButtons.setHuggingPriority(NSLayoutConstraint.Priority(999), for: .horizontal)
        for x in [fbImage, fbNote, fbButtons] as [NSView] { fallback.addArrangedSubview(x) }
        fallback.orientation = .vertical; fallback.alignment = .centerX; fallback.spacing = 6
        fallback.setCustomSpacing(16, after: fbImage); fallback.setCustomSpacing(16, after: fbNote)
        fallback.isHidden = true
        slowNote.alignment = .center; slowNote.lineBreakMode = .byWordWrapping; slowNote.cell?.wraps = true
        slowNote.maximumNumberOfLines = 2; slowNote.preferredMaxLayoutWidth = 420
        slowButtons.orientation = .horizontal; slowButtons.spacing = 8
        slowButtons.setHuggingPriority(NSLayoutConstraint.Priority(999), for: .horizontal)
        slowBox.orientation = .vertical; slowBox.alignment = .centerX; slowBox.spacing = 10
        slowBox.addArrangedSubview(slowNote); slowBox.addArrangedSubview(slowButtons)
        slowBox.isHidden = true
        // Toast (progress, "Exported →", errors)
        toastLabel.lineBreakMode = .byTruncatingMiddle
        toastLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        toastCancel.isHidden = true
        toastCancel.toolTip = L("停止导出并删掉没写完的文件", "Stop the export and delete the unfinished file")
        let toastRow = hstack([toastLabel, toastCancel], spacing: 10)
        toastRow.translatesAutoresizingMaskIntoConstraints = false
        toastChip.addSubview(toastRow)
        toastChip.isHidden = true

        let v = stage
        for x in [zoomView, playerView, iconView, fallback, spinner, slowBox, toastChip] as [NSView] {
            x.translatesAutoresizingMaskIntoConstraints = false; v.addSubview(x)
        }
        let fbW = fbImage.widthAnchor.constraint(equalToConstant: 520); fbW.priority = .defaultHigh
        let fbH = fbImage.heightAnchor.constraint(equalToConstant: 292); fbH.priority = .defaultHigh
        // The poster gives way first when the window is small (never a conflict, whatever the size)
        let fitW = fbImage.widthAnchor.constraint(lessThanOrEqualTo: v.widthAnchor, constant: -80); fitW.priority = NSLayoutConstraint.Priority(760)
        let fitH = fbImage.heightAnchor.constraint(lessThanOrEqualTo: v.heightAnchor, constant: -190); fitH.priority = NSLayoutConstraint.Priority(760)
        NSLayoutConstraint.activate([
            zoomView.topAnchor.constraint(equalTo: v.topAnchor), zoomView.bottomAnchor.constraint(equalTo: v.bottomAnchor),
            zoomView.leadingAnchor.constraint(equalTo: v.leadingAnchor), zoomView.trailingAnchor.constraint(equalTo: v.trailingAnchor),
            playerView.topAnchor.constraint(equalTo: v.topAnchor), playerView.bottomAnchor.constraint(equalTo: v.bottomAnchor),
            playerView.leadingAnchor.constraint(equalTo: v.leadingAnchor), playerView.trailingAnchor.constraint(equalTo: v.trailingAnchor),
            iconView.centerXAnchor.constraint(equalTo: v.centerXAnchor), iconView.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 160), iconView.heightAnchor.constraint(equalToConstant: 160),
            spinner.centerXAnchor.constraint(equalTo: v.centerXAnchor), spinner.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            fallback.centerXAnchor.constraint(equalTo: v.centerXAnchor),
            fallback.centerYAnchor.constraint(equalTo: v.centerYAnchor, constant: 10),
            fallback.widthAnchor.constraint(lessThanOrEqualTo: v.widthAnchor, constant: -40),
            fbW, fbH, fitW, fitH,
            fbImage.heightAnchor.constraint(greaterThanOrEqualToConstant: 0),
            slowBox.centerXAnchor.constraint(equalTo: v.centerXAnchor),
            slowBox.topAnchor.constraint(equalTo: spinner.bottomAnchor, constant: 18),
            slowBox.widthAnchor.constraint(lessThanOrEqualTo: v.widthAnchor, constant: -40),
            toastChip.centerXAnchor.constraint(equalTo: v.centerXAnchor),
            toastChip.bottomAnchor.constraint(equalTo: v.bottomAnchor, constant: -16),
            toastChip.widthAnchor.constraint(lessThanOrEqualTo: v.widthAnchor, constant: -40),
            toastRow.topAnchor.constraint(equalTo: toastChip.topAnchor, constant: 7),
            toastRow.bottomAnchor.constraint(equalTo: toastChip.bottomAnchor, constant: -7),
            toastRow.leadingAnchor.constraint(equalTo: toastChip.leadingAnchor, constant: 14),
            toastRow.trailingAnchor.constraint(equalTo: toastChip.trailingAnchor, constant: -14),
        ])
    }

    private func buildInfoPane() {
        let sep = NSView(); sep.wantsLayer = true; sep.layer?.backgroundColor = NSColor(white: 1, alpha: 0.08).cgColor
        infoStack.orientation = .vertical; infoStack.alignment = .leading; infoStack.spacing = 12
        infoStack.edgeInsets = NSEdgeInsets(top: 14, left: 18, bottom: 18, right: 14)
        infoStack.translatesAutoresizingMaskIntoConstraints = false
        let doc = FlippedView(); doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(infoStack)
        infoScroll.documentView = doc
        infoScroll.drawsBackground = true; infoScroll.backgroundColor = NSColor(white: 0.095, alpha: 1)
        infoScroll.hasVerticalScroller = true; infoScroll.autohidesScrollers = true; infoScroll.scrollerStyle = .overlay
        for x in [sep, infoScroll] as [NSView] { x.translatesAutoresizingMaskIntoConstraints = false; infoPane.addSubview(x) }
        NSLayoutConstraint.activate([
            sep.leadingAnchor.constraint(equalTo: infoPane.leadingAnchor), sep.widthAnchor.constraint(equalToConstant: 1),
            sep.topAnchor.constraint(equalTo: infoPane.topAnchor), sep.bottomAnchor.constraint(equalTo: infoPane.bottomAnchor),
            infoScroll.leadingAnchor.constraint(equalTo: sep.trailingAnchor), infoScroll.widthAnchor.constraint(equalToConstant: 267),
            infoScroll.topAnchor.constraint(equalTo: infoPane.topAnchor), infoScroll.bottomAnchor.constraint(equalTo: infoPane.bottomAnchor),
            doc.topAnchor.constraint(equalTo: infoScroll.contentView.topAnchor),
            doc.leadingAnchor.constraint(equalTo: infoScroll.contentView.leadingAnchor),
            doc.widthAnchor.constraint(equalToConstant: 267),
            infoStack.topAnchor.constraint(equalTo: doc.topAnchor), infoStack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            infoStack.trailingAnchor.constraint(equalTo: doc.trailingAnchor), infoStack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
        ])
        infoPane.isHidden = true
    }

    private func buildVideoBar() {
        videoBar.wantsLayer = true
        videoBar.layer?.backgroundColor = NSColor(white: 0.055, alpha: 1).cgColor
        timeline.onSeek = { [weak self] t in self?.seekTo(t) }
        timecodeLabel.font = Typo.osd(13, .semibold); timecodeLabel.textColor = Theme.accent
        timecodeLabel.stringValue = "00:00:00:00"
        timecodeLabel.toolTip = L("时间码（时:分:秒:帧）", "Timecode (hours:minutes:seconds:frames)")
        inOutLabel.font = Typo.osd(10.5, .medium); inOutLabel.textColor = .secondaryLabelColor
        inOutLabel.lineBreakMode = .byTruncatingTail
        inOutLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        speedPopup.addItems(withTitles: ["0.5×", "1×", "1.5×", "2×"])
        speedPopup.selectItem(at: 1)
        speedPopup.controlSize = .small; speedPopup.font = .systemFont(ofSize: 11.5)
        speedPopup.toolTip = L("播放速度", "Playback speed")
        speedPopup.onAction { [weak self] in self?.speedChanged() }
        loopCheck.title = L("循环", "Loop")
        loopCheck.controlSize = .small; loopCheck.font = .systemFont(ofSize: 11.5)
        loopCheck.toolTip = L("播完从头（或入点）再放；设了出点就在入点和出点之间循环",
                              "Start again at the end (or at the in point); with an out point, loops between in and out")
        loopCheck.state = Prefs.bool(forKey: ViewerKeys.loop) ? .on : .off
        loopCheck.onAction { [weak self] in Prefs.set(self?.loopCheck.state == .on, forKey: ViewerKeys.loop) }
        let frameBtn = CFButton(L("保存画面", "Save frame"), style: .secondary, size: .small, symbol: "camera") { [weak self] in self?.saveFrame() }
        frameBtn.toolTip = L("把当前画面存成 JPEG（⌘S）", "Save the current frame as JPEG (⌘S)")
        let exportBtn = CFButton(L("导出片段", "Export clip"), style: .secondary, size: .small, symbol: "scissors") { [weak self] in self?.exportClip() }
        exportBtn.toolTip = L("把入点到出点这一段存成 .mov，不重新压缩（⌘E）", "Save the in–out range as a .mov, without re-encoding (⌘E)")
        let row = hstack([timecodeLabel, inOutLabel, flexibleSpacer(), osdLabel(L("速度", "Speed")), speedPopup, loopCheck, frameBtn, exportBtn], spacing: 10)
        row.setCustomSpacing(14, after: timecodeLabel)
        row.setCustomSpacing(4, after: row.arrangedSubviews[3])
        for x in [timeline, row] as [NSView] { x.translatesAutoresizingMaskIntoConstraints = false; videoBar.addSubview(x) }
        NSLayoutConstraint.activate([
            timeline.topAnchor.constraint(equalTo: videoBar.topAnchor, constant: 6), timeline.heightAnchor.constraint(equalToConstant: 20),
            timeline.leadingAnchor.constraint(equalTo: videoBar.leadingAnchor, constant: 10),
            timeline.trailingAnchor.constraint(equalTo: videoBar.trailingAnchor, constant: -10),
            row.topAnchor.constraint(equalTo: timeline.bottomAnchor, constant: 4), row.heightAnchor.constraint(equalToConstant: 26),
            row.leadingAnchor.constraint(equalTo: videoBar.leadingAnchor, constant: 16),
            row.trailingAnchor.constraint(equalTo: videoBar.trailingAnchor, constant: -14),
        ])
    }

    private func buildFilmstrip() {
        let clip = CenteringClipView(); clip.drawsBackground = false
        filmScroll.contentView = clip
        filmScroll.documentView = film
        filmScroll.drawsBackground = true; filmScroll.backgroundColor = NSColor(white: 0.045, alpha: 1)
        filmScroll.hasHorizontalScroller = true; filmScroll.hasVerticalScroller = false
        filmScroll.autohidesScrollers = true; filmScroll.scrollerStyle = .overlay
        film.thumb = { [weak self] i in self?.filmThumb(i) }
        film.placeholder = { [weak self] i in
            guard let self, i < self.media.count else { return nil }
            return FileIcons.icon(for: self.items[self.media[i]])
        }
        film.isVideo = { [weak self] i in
            guard let self, i < self.media.count else { return false }
            return self.items[self.media[i]].isVideo
        }
        film.onPick = { [weak self] i in
            guard let self, i < self.media.count, self.media[i] != self.index else { return }
            self.index = self.media[i]; self.load()
        }
        filmScroll.isHidden = true
    }

    /// Leave room for the real traffic-light buttons (their size / count depends on the window style and OS)
    private func updateBarInset() {
        guard let p = panel, let bar else { return }
        var maxX: CGFloat = 0
        if !p.styleMask.contains(.fullScreen) {
            for t in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                if let b = p.standardWindowButton(t), !b.isHidden, b.superview != nil {
                    maxX = max(maxX, b.convert(b.bounds, to: nil).maxX)
                }
            }
        }
        bar.edgeInsets.left = maxX > 0 ? ceil(maxX) + 14 : 16
    }
    func windowDidResize(_ notification: Notification) { updateBarInset() }
    func windowWillEnterFullScreen(_ notification: Notification) { fullScreenMoving = true }
    func windowWillExitFullScreen(_ notification: Notification) { fullScreenMoving = true }
    func windowDidEnterFullScreen(_ notification: Notification) { fullScreenMoving = false; updateBarInset(); refreshTools() }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { fullScreenMoving = false }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { fullScreenMoving = false }
    func windowDidExitFullScreen(_ notification: Notification) {
        fullScreenMoving = false
        updateBarInset(); refreshTools()
        if pendingClose { pendingClose = false; panel?.orderOut(nil) }
    }
    func windowWillClose(_ notification: Notification) { stopSlideshow(); stopVideo(); cancelOriginal(); cancelExport(); hideOverlay() }

    // MARK: Panels (info / filmstrip)

    private var filmOn: Bool { Prefs.object(forKey: ViewerKeys.film) == nil ? true : Prefs.bool(forKey: ViewerKeys.film) }
    private var infoOn: Bool { Prefs.bool(forKey: ViewerKeys.info) }

    private func applyFilm() {
        let on = filmOn && !media.isEmpty
        filmScroll.isHidden = !on
        filmH?.constant = on ? FilmstripView.height : 0
        filmButton.setSymbol(filmOn ? "film.fill" : "film")
        if on { film.needsDisplay = true; DispatchQueue.main.async { [weak self] in self?.film.scrollCurrentIntoView() } }
    }
    private func toggleFilm() { Prefs.set(!filmOn, forKey: ViewerKeys.film); applyFilm() }

    private func applyInfo() {
        infoPane.isHidden = !infoOn
        infoW?.constant = infoOn ? 268 : 0
        infoButton.setSymbol(infoOn ? "info.circle.fill" : "info.circle")
    }
    private func toggleInfo() { Prefs.set(!infoOn, forKey: ViewerKeys.info); applyInfo() }

    private func filmThumb(_ i: Int) -> NSImage? {
        guard i < media.count, let root, let engine else { return nil }
        let e = items[media[i]]
        let key = "\(root.spec):\(e.path)@film"
        if let img = ThumbnailStore.shared.cached(key) { return img }
        guard !filmRequested.contains(key) else { return nil }
        filmRequested.insert(key)
        let link = e.fileID.flatMap { meta[$0]?.thumbnailLink }
        let path = e.path
        Task { [weak self] in
            let img = await ThumbnailStore.shared.load(key) {
                if let fid = e.fileID, let link { return await engine.driveThumbnail(remote: root.remote, fileID: fid, link: link, px: 220) }
                if let lp = await engine.localPath(remote: root.remote, path: path) { return await ThumbnailStore.quickLook(path: lp, px: 110) }
                return nil
            }
            guard let self, img != nil, let j = self.media.firstIndex(where: { $0 < self.items.count && self.items[$0].path == path }) else { return }
            self.film.setNeedsDisplay(self.film.rect(j))
        }
        return nil
    }

    // MARK: Loading

    private func step(_ d: Int) {
        guard !items.isEmpty else { return }
        index = (index + d + items.count) % items.count
        load()
    }

    private func details(_ e: RemoteEntry) -> [String] {
        var d = [e.size >= 0 ? Format.bytes(e.size) : "—", FileIcons.kind(e)]
        if let m = e.fileID.flatMap({ meta[$0] }) {
            if let w = m.width, let h = m.height { d.append("\(w)×\(h)") }
            if let ms = m.durationMs { d.append(Format.timecode(Double(ms) / 1000)) }
        }
        return d
    }

    private func load() {
        guard let engine, let root, index < items.count else { return }
        let e = items[index]
        loadToken += 1; let token = loadToken
        titleLabel.stringValue = e.name
        detailLabel.stringValue = details(e).joined(separator: "  ·  ") + "     " + L("按 ? 看快捷键 · 空格关闭", "? for shortcuts · Space to close")
        stopVideo(); cancelOriginal(); hideToast()
        zoomView.clear(); baseImage = nil; showingOriginal = false; rotation = 0; localFile = nil; fullPixel = .zero
        zoomView.isHidden = true; playerView.isHidden = true; iconView.isHidden = true; fallback.isHidden = true; slowBox.isHidden = true
        info = baseInfo(e); starred = nil
        film.current = media.firstIndex(of: index) ?? -1
        film.scrollCurrentIntoView()
        refreshInfo(); refreshTools()
        spinner.startAnimation(nil)
        fetchDetails(e, token: token)
        if e.isVideo {
            if Self.unplayable.contains(e.ext) {
                showFallback(e, note: L("\(e.ext.uppercased()) 格式没法在这里播放。", "\(e.ext.uppercased()) files can't play here."))
                return
            }
            if let url = engine.serveURL(spec: root.spec, path: e.path) { startVideo(e, url: url, token: token); return }
        }
        if e.isImage { loadPhoto(e, token: token); return }
        spinner.stopAnimation(nil)
        showIcon(e)
    }

    private func baseInfo(_ e: RemoteEntry) -> MediaInfo {
        var m = MediaInfo()
        m.isVideo = e.isVideo
        if e.size >= 0 { m.bytes = e.size }
        if let d = e.fileID.flatMap({ meta[$0] }) {
            m.width = d.width; m.height = d.height
            if let ms = d.durationMs { m.duration = Double(ms) / 1000 }
        }
        return m
    }

    /// Google Drive: camera / lens / exposure / location and the star
    private func fetchDetails(_ e: RemoteEntry, token: Int) {
        guard let engine, let root, let fid = e.fileID, engine.remote(named: root.remote)?.isDrive == true else { return }
        Task { [weak self] in
            guard let j = await engine.driveMediaDetails(remote: root.remote, fileID: fid), let self, token == self.loadToken else { return }
            let d = MediaInfo.fromDrive(j)
            if e.isVideo { self.info.fill(from: d) } else { var x = d; x.fill(from: self.info); self.info = x }
            self.starred = j["starred"] as? Bool
            if e.isImage, let w = d.width, let h = d.height, w > 0, h > 0 { self.adoptDriveSize(CGSize(width: w, height: h)) }
            self.refreshInfo(); self.refreshTools()
        }
    }

    /// Drive's pixel size from files.get, for when the listing had none: before the thumbnail arrives it lets loadPhoto
    /// judge the thumbnail; after, it fixes the 100 % scale and whether the original is still needed.
    private func adoptDriveSize(_ size: CGSize) {
        guard !showingOriginal, localFile == nil else { return }
        guard let cg = baseImage else {
            if fullPixel == .zero { fullPixel = size }
            return
        }
        let iw = CGFloat(cg.width), ih = CGFloat(cg.height)
        var full = size
        if (full.width > full.height) != (iw > ih), abs(iw - ih) > 1 { full = CGSize(width: full.height, height: full.width) }  // pre-rotation sizes
        if full.width < iw { full = CGSize(width: iw, height: ih) }
        guard full != fullPixel else { return }
        fullPixel = full
        showingOriginal = max(full.width, full.height) <= max(iw, ih) + 1
        applyRotation(keepZoom: false)   // rotation-aware; a new pixel size refits anyway
    }

    // MARK: Photos

    private func loadPhoto(_ e: RemoteEntry, token: Int) {
        guard let engine, let root else { return }
        if let fid = e.fileID, let m = meta[fid], let w = m.width, let h = m.height { fullPixel = CGSize(width: w, height: h) }
        let link = e.fileID.flatMap { meta[$0]?.thumbnailLink }
        let force = testForceStream, px = Self.previewPx
        Task { [weak self] in
            guard let self else { return }
            // Local (alias) files: decode straight from disk, a 2400 px version first for big ones
            let lp = force ? nil : await engine.localPath(remote: root.remote, path: e.path)
            guard token == self.loadToken else { return }
            if let lp {
                let url = URL(fileURLWithPath: lp)
                self.localFile = url
                let (dec, exif) = await Task.detached(priority: .userInitiated) {
                    (ImageDecode.decode(url, maxPixel: px), MediaInfo.fromImage(url: url))
                }.value
                guard token == self.loadToken else { return }
                var x = exif; x.fill(from: self.info); self.info = x
                self.refreshInfo()
                if let dec { self.showPhoto(dec, keepZoom: false) } else { self.photoFailed(e) }
                return
            }
            // Google Drive: its 2400 px thumbnail at once; the original when you zoom in
            if let fid = e.fileID, let link, let img = await engine.driveThumbnail(remote: root.remote, fileID: fid, link: link, px: px),
               let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                guard token == self.loadToken else { return }
                // Without Drive's pixel size (some RAW / PSD / TIFF, files Drive hasn't processed yet) the thumbnail may be a
                // small embedded preview: never call it the original then. full stays .zero, so showPhoto keeps the
                // Original button and zoom-to-load working; fetchDetails fills in the real size if Drive knows it.
                self.showPhoto(self.driveThumbResult(cg), keepZoom: false)
                return
            }
            // Other clouds (no thumbnails): fetch the original
            guard token == self.loadToken else { return }
            await self.loadOriginal(e, token: token, auto: true)
        }
    }

    /// Drive's 2400 px thumbnail: the original only when Drive's pixel size says it is that big
    private func driveThumbResult(_ cg: CGImage) -> ImageDecode.Result {
        let full = fullPixel
        let isFull = full.width > 0 && full.height > 0 && CGFloat(max(cg.width, cg.height)) >= max(full.width, full.height) - 1
        return ImageDecode.Result(image: cg, full: full, isFull: isFull)
    }

    private func showPhoto(_ r: ImageDecode.Result, keepZoom: Bool) {
        spinner.stopAnimation(nil)
        baseImage = r.image
        let iw = CGFloat(r.image.width), ih = CGFloat(r.image.height)
        let sizeKnown = r.isFull || (r.full.width > 0 && r.full.height > 0)
        var full = r.full
        if !sizeKnown || r.isFull { full = CGSize(width: iw, height: ih) }
        else if (full.width > full.height) != (iw > ih), abs(iw - ih) > 1 { full = CGSize(width: full.height, height: full.width) }  // Drive sizes can be pre-rotation
        if full.width < iw { full = CGSize(width: iw, height: ih) }
        fullPixel = full
        // An unknown original size is not "this is the original": keep the Original button / zoom-to-load
        showingOriginal = r.isFull || (sizeKnown && max(full.width, full.height) <= max(iw, ih) + 1)
        applyRotation(keepZoom: keepZoom)
        zoomView.isHidden = false; iconView.isHidden = true
        if info.width == nil || info.height == nil { info.width = Int(full.width); info.height = Int(full.height); refreshInfo() }
        refreshTools()
    }

    private func applyRotation(keepZoom: Bool) {
        guard let cg = baseImage else { return }
        let img = ImageDecode.rotated(cg, quarterTurns: rotation)
        let px = rotation % 2 != 0 ? CGSize(width: fullPixel.height, height: fullPixel.width) : fullPixel
        zoomView.setImage(NSImage(cgImage: img, size: NSSize(width: img.width, height: img.height)), pixelSize: px, keepZoom: keepZoom)
    }

    private func rotate(_ d: Int) {
        guard baseImage != nil else { return }
        rotation = ((rotation + d) % 4 + 4) % 4
        applyRotation(keepZoom: false)
    }

    private func photoFailed(_ e: RemoteEntry) {
        spinner.stopAnimation(nil)
        showIcon(e)
        toast(L("macOS 打不开这张图片", "macOS can't open this image"))
    }

    private func zoomChanged() {
        zoomLabel.stringValue = (zoomView.isFit ? L("适应窗口 ", "FIT ") : "") + "\(zoomView.percent)%"
        // Past "fit" the preview runs out of pixels: bring in the original
        guard baseImage != nil, !showingOriginal, !originalLoading, index < items.count, !zoomView.isFit,
              zoomView.magnification > zoomView.fitMagnification * 1.02 else { return }
        let e = items[index], token = loadToken
        Task { [weak self] in await self?.loadOriginal(e, token: token, auto: false) }
    }

    private func originalTapped() {
        guard index < items.count else { return }
        let e = items[index], token = loadToken
        Task { [weak self] in await self?.loadOriginal(e, token: token, auto: false) }
    }

    static var originalCacheDir: URL {
        guard isTestDataDir else { return ThumbnailStore.cacheDir }
        let d = AppPaths.supportDir.appendingPathComponent("viewer-cache", isDirectory: true)   // tests never touch ~/Library/Caches
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// The full-size original: straight from disk for local files, otherwise downloaded through the local rclone
    /// into the thumbnail cache (≤ 300 MB, with progress)
    private func loadOriginal(_ e: RemoteEntry, token: Int, auto: Bool) async {
        guard token == loadToken, !showingOriginal, !originalLoading, let engine, let root else { return }
        if let local = localFile {
            originalLoading = true; refreshTools()
            let dec = await Task.detached(priority: .userInitiated) { ImageDecode.decode(local, maxPixel: nil) }.value
            // A newer photo owns originalLoading now (load() already reset it through cancelOriginal())
            guard token == loadToken else { return }
            originalLoading = false
            if let dec { showPhoto(dec, keepZoom: true) } else { toast(L("macOS 打不开这张原图", "macOS can't open this original")) }
            refreshTools()
            return
        }
        guard e.size >= 0, e.size <= Self.maxOriginalBytes, let url = engine.serveURL(spec: root.spec, path: e.path) else {
            if auto { spinner.stopAnimation(nil); showIcon(e) }
            toast(e.size > Self.maxOriginalBytes
                  ? L("原图超过 300 MB，这里只显示预览；需要的话请下载。", "The original is over 300 MB, so only the preview is shown here. Download it to see it all.")
                  : L("读不到原图", "Can't load the original"))
            return
        }
        originalLoading = true; originalFraction = 0; refreshTools()
        if baseImage == nil { toast(L("正在加载原图…", "Loading the original…"), sticky: true) }
        let file = await downloadOriginal(url, e: e, token: token)
        guard token == loadToken else { return }
        originalLoading = false
        var dec: ImageDecode.Result? = nil
        if let file {
            let (d, exif) = await Task.detached(priority: .userInitiated) {
                (ImageDecode.decode(file, maxPixel: nil), MediaInfo.fromImage(url: file))
            }.value
            guard token == loadToken else { return }
            dec = d
            info.fill(from: exif); refreshInfo()
        }
        if let dec {
            hideToast()
            showPhoto(dec, keepZoom: baseImage != nil)
        } else {
            if baseImage == nil { spinner.stopAnimation(nil); showIcon(e) }
            toast(file == nil ? L("原图下载失败", "Couldn't download the original") : L("macOS 打不开这张原图", "macOS can't open this original"))
        }
        refreshTools()
    }

    private func cacheKey(_ e: RemoteEntry) -> String {
        let raw = e.fileID ?? "\(root?.spec ?? ""):\(e.path)|\(e.size)|\(e.modTime?.timeIntervalSince1970 ?? 0)"
        return SHA256.hash(data: Data(raw.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private func downloadOriginal(_ url: URL, e: RemoteEntry, token: Int) async -> URL? {
        let dir = Self.originalCacheDir
        let dest = dir.appendingPathComponent("orig-\(cacheKey(e)).\(e.ext.isEmpty ? "img" : e.ext)")
        if let a = try? FileManager.default.attributesOfItem(atPath: dest.path), (a[.size] as? NSNumber)?.int64Value == e.size {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: dest.path)
            originalProgressChanged(1, token: token)
            return dest
        }
        var req = URLRequest(url: url); req.timeoutInterval = 120
        for (k, v) in engine?.serveHeaders ?? [:] { req.setValue(v, forHTTPHeaderField: k) }
        var myTask: URLSessionDownloadTask?
        var myObs: NSKeyValueObservation?
        let out: URL? = await withCheckedContinuation { (cont: CheckedContinuation<URL?, Never>) in
            let task = URLSession.shared.downloadTask(with: req) { tmp, resp, _ in
                var result: URL? = nil
                if let tmp, ((resp as? HTTPURLResponse)?.statusCode ?? 0) / 100 == 2 {
                    try? FileManager.default.removeItem(at: dest)
                    if (try? FileManager.default.moveItem(at: tmp, to: dest)) != nil { result = dest }
                }
                cont.resume(returning: result)
            }
            let obs = task.progress.observe(\.fractionCompleted) { [weak self] p, _ in
                let f = p.fractionCompleted
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.originalProgressChanged(f, token: token) } }
            }
            myTask = task; myObs = obs
            originalTask = task; progressObs = obs
            task.resume()
        }
        // A cancelled download resumes late: by then a newer photo may have started its own, so only clear what's ours
        myObs?.invalidate()
        if originalTask === myTask { originalTask = nil }
        if progressObs === myObs { progressObs = nil }
        if out != nil {
            originalProgressChanged(1, token: token)
            Task.detached(priority: .utility) { Self.pruneOriginals(in: dir, keeping: dest) }
        }
        return out
    }

    private func originalProgressChanged(_ f: Double, token: Int) {
        guard token == loadToken else { return }
        testProgressMax = max(testProgressMax, f)
        guard originalLoading else { return }
        originalFraction = f
        refreshTools()
        if baseImage == nil { toast(L("正在加载原图… ", "Loading the original… ") + "\(Int(f * 100))%", sticky: true) }
    }

    private func cancelOriginal() {
        originalTask?.cancel(); originalTask = nil
        progressObs?.invalidate(); progressObs = nil
        originalLoading = false
    }

    /// Keep at most 2 GB of downloaded originals (oldest go first)
    nonisolated static func pruneOriginals(in dir: URL, keeping: URL, limit: Int64 = 2_000_000_000) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else { return }
        let origs = files.filter { $0.lastPathComponent.hasPrefix("orig-") }.map { u -> (URL, Date, Int64) in
            let v = try? u.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return (u, v?.contentModificationDate ?? .distantPast, Int64(v?.fileSize ?? 0))
        }.sorted { $0.1 > $1.1 }
        var total: Int64 = 0
        for (u, _, s) in origs {
            total += s
            if total > limit, u.lastPathComponent != keeping.lastPathComponent { try? fm.removeItem(at: u) }
        }
    }

    // MARK: Toolbar state

    private func refreshTools() {
        guard index < items.count else { return }
        let e = items[index]
        photoTools.isHidden = baseImage == nil
        if originalLoading {
            originalButton.setTitle(L("原图", "Original") + " \(Int(originalFraction * 100))%"); originalButton.isEnabled = false
        } else if showingOriginal {
            originalButton.setTitle(L("原图 ✓", "Original ✓")); originalButton.isEnabled = false
        } else {
            originalButton.setTitle(L("原图", "Original")); originalButton.isEnabled = true
        }
        slideButton.isHidden = items.filter(\.isImage).count < 2
        slideButton.setSymbol(slideTimer == nil ? "play.rectangle" : "pause.rectangle.fill")
        let drive = root.flatMap { engine?.remote(named: $0.remote)?.isDrive } ?? false
        starButton.isHidden = !(drive && e.fileID != nil)
        starButton.setSymbol(starred == true ? "star.fill" : "star")
        starButton.toolTip = starred == true ? L("取消星标（S）", "Unstar (S)") : L("加星标（S）", "Star (S)")
        let fs = panel?.styleMask.contains(.fullScreen) == true
        fullButton.setSymbol(fs ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
        filmButton.isHidden = media.isEmpty
    }

    private func refreshInfo() {
        guard index < items.count else { return }
        let e = items[index]
        infoStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let head = osdLabel(L("信息", "Info"), color: Theme.accent)
        let name = makeLabel(e.name, size: 13, weight: .semibold, multiline: true)
        name.preferredMaxLayoutWidth = 230
        let kind = makeLabel(FileIcons.kind(e), size: 11.5, color: .secondaryLabelColor)
        var views: [NSView] = [head, name, kind]
        let numeric: Set<String> = ["size", "dimensions", "duration", "fps", "bitrate", "focal", "aperture", "shutter", "iso", "location"]
        for r in info.rows {
            let k = osdLabel(r.key, size: 9.5)
            let v = makeLabel(r.value, size: 12.5, multiline: true)
            v.isSelectable = true; v.preferredMaxLayoutWidth = 230
            if numeric.contains(r.id) { v.font = Typo.number(12.5) }
            var col: [NSView] = [k, v]
            if r.id == "location", let la = info.latitude, let lo = info.longitude,
               let u = URL(string: String(format: "https://maps.apple.com/?ll=%.6f,%.6f&q=%.6f,%.6f", la, lo, la, lo)) {
                col.append(CFButton(L("在地图中显示", "Show in Maps"), style: .plain, size: .small, symbol: "map") { NSWorkspace.shared.open(u) })
            }
            views.append(vstack(col, spacing: 3))
        }
        if info.rows.isEmpty {
            views.append(captionLabel(L("这个文件没有更多信息。", "No more details for this file."), maxWidth: 230, color: .tertiaryLabelColor))
        }
        if root.flatMap({ engine?.remote(named: $0.remote)?.isDrive }) == true, let fid = e.fileID {
            let link = meta[fid]?.webViewLink ?? "https://drive.google.com/file/d/\(fid)/view"
            if let u = URL(string: link) {
                views.append(CFButton(L("在 Google Drive 中打开", "Open in Google Drive"), style: .plain, size: .small, symbol: "safari") { NSWorkspace.shared.open(u) })
            }
        }
        for v in views { infoStack.addArrangedSubview(v) }
        infoStack.setCustomSpacing(6, after: head); infoStack.setCustomSpacing(2, after: name); infoStack.setCustomSpacing(16, after: kind)
    }

    // MARK: Star / slideshow / overlay / toast

    private func toggleStar() {
        guard index < items.count, let engine, let root, let fid = items[index].fileID, engine.remote(named: root.remote)?.isDrive == true else {
            toast(L("星标只适用于 Google Drive 里的文件", "Stars are for files on Google Drive")); return
        }
        let want = !(starred ?? false), token = loadToken, name = items[index].name
        starred = want; refreshTools()
        Task { [weak self] in
            let r = await engine.driveSetStarred(remote: root.remote, fileID: fid, starred: want)
            guard let self else { return }
            if let r {
                if token == self.loadToken { self.starred = r; self.refreshTools() }
                self.toast(r ? L("已加星标：", "Starred: ") + name : L("已取消星标：", "Unstarred: ") + name)
                engine.addLog(.info, (r ? L("已加星标：", "Starred: ") : L("已取消星标：", "Unstarred: ")) + name)
            } else {
                if token == self.loadToken { self.starred = !want; self.refreshTools() }
                self.toast(L("没能修改星标（网络或权限问题）", "Couldn't change the star (network or permission problem)"))
            }
        }
    }

    private func toggleSlideshow() { slideTimer == nil ? startSlideshow() : stopSlideshow() }
    private func startSlideshow() {
        guard items.filter(\.isImage).count >= 2 else { toast(L("这个文件夹里没有别的照片", "No other photos in this folder")); return }
        let t = Timer(timeInterval: 3, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.nextSlide() } }
        RunLoop.main.add(t, forMode: .common)
        slideTimer = t
        if index < items.count, !items[index].isImage { nextSlide() }
        toast(L("幻灯片：每 3 秒换一张（P 停止）", "Slideshow: a new photo every 3 s (P to stop)"))
        refreshTools()
    }
    private func stopSlideshow() {
        guard slideTimer != nil else { return }
        slideTimer?.invalidate(); slideTimer = nil
        refreshTools()
    }
    private func nextSlide() {
        guard !items.isEmpty else { return }
        var i = index
        for _ in 0..<items.count {
            i = (i + 1) % items.count
            if items[i].isImage { break }
        }
        if i != index { index = i; load() }
    }

    private func toggleOverlay() { overlay == nil ? showOverlay() : hideOverlay() }
    private func showOverlay() {
        guard let v = rootView else { return }
        let o = viewerShortcutSheet()
        o.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(o)
        NSLayoutConstraint.activate([o.centerXAnchor.constraint(equalTo: v.centerXAnchor), o.centerYAnchor.constraint(equalTo: v.centerYAnchor, constant: 10)])
        let tap = NSClickGestureRecognizer(target: self, action: #selector(overlayTapped))
        o.addGestureRecognizer(tap)
        overlay = o
        fadeIn(o)
    }
    @objc private func overlayTapped() { hideOverlay() }
    private func hideOverlay() { overlay?.removeFromSuperview(); overlay = nil }

    private func toast(_ s: String, sticky: Bool = false, cancellable: Bool = false) {
        toastToken += 1
        let t = toastToken
        toastLabel.stringValue = s
        toastCancel.isHidden = !cancellable
        toastChip.isHidden = false
        guard !sticky else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            MainActor.assumeIsolated { if self?.toastToken == t { self?.toastChip.isHidden = true } }
        }
    }
    private func hideToast() { toastToken += 1; toastChip.isHidden = true }

    // MARK: Video

    private var player: AVPlayer? { playerView.isHidden ? nil : playerView.player }
    private var isPlaying: Bool { (player?.rate ?? 0) != 0 }
    private var currentTime: Double {
        let t = player?.currentItem?.currentTime().seconds ?? 0
        return t.isFinite ? t : 0
    }
    private var currentDuration: Double {
        let d = player?.currentItem?.duration.seconds ?? .nan
        return d.isFinite && d > 0 ? d : (info.duration ?? 0)
    }

    /// Stream through the local rclone (Range requests, so scrubbing works). Watch for failures and buffering.
    private func startVideo(_ e: RemoteEntry, url: URL, token: Int) {
        guard let engine else { return }
        let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": engine.serveHeaders])
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        player.actionAtItemEnd = .pause
        if let v = Prefs.object(forKey: ViewerKeys.volume) as? NSNumber { player.volume = min(max(v.floatValue, 0), 1) }
        player.isMuted = Prefs.bool(forKey: ViewerKeys.muted)
        player.defaultRate = playSpeed
        playerView.player = player
        playerView.isHidden = false
        fps = 0; inPoint = nil; outPoint = nil; lastRate = playSpeed
        setVideoBar(true)
        videoStarted = Date()
        player.play()
        failObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, token == self.loadToken else { return }
                self.videoFailed(e)
            }
        }
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.videoEnded(token: token) }
        }
        let tok = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timeObserver = (player, tok)
        // Remember the volume the user picks in the player controls
        volumeObs = [
            player.observe(\.volume, options: [.new]) { p, _ in let v = p.volume; DispatchQueue.main.async { Prefs.set(v, forKey: ViewerKeys.volume) } },
            player.observe(\.isMuted, options: [.new]) { p, _ in let m = p.isMuted; DispatchQueue.main.async { Prefs.set(m, forKey: ViewerKeys.muted) } },
        ]
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollVideo(e, token: token) }
        }
        RunLoop.main.add(t, forMode: .common)
        watch = t
        Task { [weak self] in
            let m = await MediaInfo.fromAsset(asset)
            guard let self, token == self.loadToken else { return }
            var x = m; x.fill(from: self.info); self.info = x
            self.fps = m.frameRate ?? 0
            self.refreshInfo(); self.tick(); self.inOutChanged()
        }
    }

    private func pollVideo(_ e: RemoteEntry, token: Int) {
        guard token == loadToken, let player = playerView.player, let item = player.currentItem else {
            watch?.invalidate(); watch = nil; return
        }
        if item.status == .failed || player.status == .failed { videoFailed(e); return }
        // Still not open after 20 s: a big file on a slow link, or a format macOS silently can't open. Keep trying,
        // and offer the ways out next to the spinner (not the "can't play" poster: it may just be slow).
        if item.status == .unknown, let s = videoStarted, Date().timeIntervalSince(s) > 20, slowBox.isHidden { showSlowStart(e) }
        if item.status == .readyToPlay, !slowBox.isHidden { slowBox.isHidden = true }
        let buffering = item.status == .unknown || player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        if buffering { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
    }

    private func setVideoBar(_ on: Bool) {
        videoBar.isHidden = !on
        videoH?.constant = on ? 62 : 0
        timeline.inPoint = nil; timeline.outPoint = nil
        if on { timeline.time = 0; timeline.duration = info.duration ?? 0; timecodeLabel.stringValue = frameTimecode(0, fps: fps); inOutChanged() }
    }

    private func tick() {
        guard let p = player, p.currentItem != nil else { return }
        let t = currentTime
        timeline.duration = currentDuration
        timeline.time = t
        timecodeLabel.stringValue = frameTimecode(t, fps: fps)
        if p.rate != 0 { lastRate = p.rate }
        // Loop between in and out
        if loopCheck.state == .on, p.rate > 0, let out = outPoint, t >= out { seekTo(inPoint ?? 0) }
    }

    private func videoEnded(token: Int) {
        guard token == loadToken, loopCheck.state == .on, let p = player else { return }
        let rate = lastRate > 0 ? lastRate : playSpeed
        p.seek(to: CMTime(seconds: inPoint ?? 0, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] done in
            guard done else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { if token == self?.loadToken { self?.player?.rate = rate } } }
        }
    }

    private func seekTo(_ t: Double) {
        guard let p = player else { return }
        let d = currentDuration
        let c = max(0, d > 0 ? min(t, d) : t)
        timeline.time = c
        p.seek(to: CMTime(seconds: c, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.tick() } }
        }
    }
    private func seekBy(_ d: Double) { seekTo(currentTime + d) }

    private func stepFrame(_ n: Int) {
        guard let p = player, let item = p.currentItem else { return }
        p.pause()
        item.step(byCount: n)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in MainActor.assumeIsolated { self?.tick() } }
    }

    /// K: play / pause at the chosen speed
    private func togglePlay() {
        guard let p = player else { return }
        if p.rate != 0 { p.pause() } else { p.rate = playSpeed }
    }
    /// L: play forward; again → 2×, then 4×
    private func playForward() {
        guard let p = player else { return }
        let r = p.rate
        p.rate = r < 1 ? 1 : (r < 2 ? 2 : 4)
    }
    /// J: play backwards (same ladder) when the stream allows it, otherwise jump back 5 s
    private func playReverse() {
        guard let p = player, let item = p.currentItem else { return }
        guard item.canPlayReverse else { seekBy(-5); return }
        let r = p.rate
        var n: Float = r > -1 ? -1 : (r > -2 ? -2 : -4)
        if n < -1 && !item.canPlayFastReverse { n = -1 }
        p.rate = n
    }

    private func speedChanged() {
        let speeds: [Float] = [0.5, 1, 1.5, 2]
        let i = speedPopup.indexOfSelectedItem
        guard i >= 0, i < speeds.count else { return }
        playSpeed = speeds[i]
        player?.defaultRate = playSpeed
        if let p = player, p.rate > 0 { p.rate = playSpeed }
    }

    private func setIn() {
        let t = currentTime
        inPoint = t
        if let o = outPoint, o <= t { outPoint = nil }
        inOutChanged()
    }
    private func setOut() {
        let t = currentTime
        outPoint = t
        if let i = inPoint, i >= t { inPoint = nil }
        inOutChanged()
    }
    private func clearInOut() { inPoint = nil; outPoint = nil; inOutChanged() }
    private func inOutChanged() {
        timeline.inPoint = inPoint; timeline.outPoint = outPoint
        if inPoint == nil && outPoint == nil {
            inOutLabel.attributedStringValue = osdString(L("按 I / O 设入点、出点", "I / O  mark in & out"), color: .tertiaryLabelColor, size: 10.5)
        } else {
            let a = inPoint ?? 0, b = outPoint ?? currentDuration
            inOutLabel.attributedStringValue = osdString("IN \(frameTimecode(a, fps: fps))   OUT \(frameTimecode(b, fps: fps))   Δ \(MediaInfo.durationText(max(0, b - a)))",
                                                         color: .secondaryLabelColor, size: 10.5)
        }
    }

    private func fileTimecode(_ s: Double) -> String { frameTimecode(s, fps: fps).replacingOccurrences(of: ":", with: ".") }

    /// Save panel (default: Downloads); tests write to testExportDir instead
    private func chooseDestination(name: String, type: UTType) -> URL? {
        if let d = testExportDir { return d.appendingPathComponent(name) }
        let sp = NSSavePanel()
        sp.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        sp.nameFieldStringValue = name
        sp.allowedContentTypes = [type]
        sp.canCreateDirectories = true
        guard sp.runModal() == .OK else { return nil }
        return sp.url
    }

    /// ⌘E: the in–out range as a .mov (passthrough = no re-encoding; falls back to highest quality).
    /// Needs an in or out point (never the whole camera file by accident), checks the free space, and can be cancelled.
    private func exportClip() {
        guard !exporting, let item = player?.currentItem, index < items.count else { return }
        let e = items[index]
        guard inPoint != nil || outPoint != nil else { toast(L("先按 I / O 设好入点和出点", "Mark in and out points first (I / O)")); return }
        let dur = currentDuration
        let a = inPoint ?? 0, b = outPoint ?? dur
        guard b - a >= 0.05 else { toast(L("先按 I / O 设好入点和出点", "Mark in and out points first (I / O)")); return }
        player?.pause()
        let base = (e.name as NSString).deletingPathExtension
        guard let dest = chooseDestination(name: "\(base)_\(fileTimecode(a))-\(fileTimecode(b)).mov", type: .quickTimeMovie) else { return }
        // Passthrough copies the original bytes: about this share of the file. Don't start what can't fit.
        if e.size > 0, dur > 0 {
            let need = Int64(Double(e.size) * min(1, (b - a) / dur) * 1.05)
            let free = testFreeSpace ?? (try? dest.deletingLastPathComponent()
                .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
            if let free, need > free {
                toast(L("空间不够：这一段大约 \(Format.bytes(need))，这个磁盘只剩 \(Format.bytes(free))",
                        "Not enough space: this clip is about \(Format.bytes(need)), only \(Format.bytes(free)) free on that disk"))
                return
            }
        }
        exporting = true; exportCancelled = false
        toast(L("正在导出片段…", "Exporting the clip…"), sticky: true, cancellable: true)
        let asset = item.asset
        let range = CMTimeRange(start: CMTime(seconds: a, preferredTimescale: 600), end: CMTime(seconds: b, preferredTimescale: 600))
        Task { [weak self] in
            guard let self else { return }
            let err = await self.export(asset: asset, range: range, to: dest)
            self.exporting = false
            if self.exportCancelled {
                self.exportCancelled = false
                self.testLastExport = nil; self.testLastExportError = "cancelled"
                self.toast(L("已取消导出", "Export cancelled"))
            } else if let err {
                self.testLastExport = nil; self.testLastExportError = err
                self.toast(L("导出失败：", "Export failed: ") + err)
            } else {
                self.testLastExport = dest
                self.toast(L("已导出 → ", "Exported → ") + dest.deletingLastPathComponent().lastPathComponent + "/" + dest.lastPathComponent)
                self.engine?.addLog(.success, L("已导出片段：", "Clip exported: ") + dest.path)
            }
        }
    }

    /// Cancel button in the export toast; also when the viewer closes
    private func cancelExport() {
        guard exporting, !exportCancelled else { return }
        exportCancelled = true
        exportSession?.cancelExport()
        toast(L("正在取消导出…", "Cancelling the export…"), sticky: true)
    }

    private func export(asset: AVAsset, range: CMTimeRange, to url: URL) async -> String? {
        // The export runs on a composition of the in–out range: AVAssetExportSession refuses a plain HTTP asset
        // (the local rclone stream) with "Operation Stopped", but exports a composition built from its tracks.
        let comp = AVMutableComposition()
        do {
            let tracks = try await asset.loadTracks(withMediaType: .video) + asset.loadTracks(withMediaType: .audio)
            for t in tracks {
                let r = range.intersection(try await t.load(.timeRange))
                guard !r.isEmpty, let ct = comp.addMutableTrack(withMediaType: t.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
                try ct.insertTimeRange(r, of: t, at: r.start - range.start)
                ct.preferredTransform = try await t.load(.preferredTransform)
            }
        } catch { return error.localizedDescription }
        guard !comp.tracks.isEmpty else { return L("没有找到视频轨道", "no video track found") }
        var lastError = L("未知错误", "unknown error")
        var started = false
        for preset in [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality] {
            if exportCancelled { break }
            guard let s = AVAssetExportSession(asset: comp, presetName: preset), s.supportedFileTypes.contains(.mov) else { continue }
            try? FileManager.default.removeItem(at: url)
            started = true
            s.outputURL = url; s.outputFileType = .mov
            exportSession = s
            let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.exportCancelled, let s = self.exportSession else { return }
                    self.toast(L("正在导出片段… ", "Exporting the clip… ") + "\(Int(s.progress * 100))%", sticky: true, cancellable: true)
                }
            }
            RunLoop.main.add(t, forMode: .common)
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in s.exportAsynchronously { c.resume() } }
            t.invalidate()
            exportSession = nil
            if s.status == .completed && !exportCancelled { return nil }
            lastError = s.error?.localizedDescription ?? lastError
        }
        if started { try? FileManager.default.removeItem(at: url) }   // no half-written clip left behind
        return lastError
    }

    /// ⌘S: the exact frame under the playhead as a JPEG
    private func saveFrame() {
        guard let item = player?.currentItem, index < items.count else { return }
        player?.pause()
        let t = item.currentTime()
        let base = (items[index].name as NSString).deletingPathExtension
        guard let dest = chooseDestination(name: "\(base)_\(fileTimecode(t.seconds)).jpg", type: .jpeg) else { return }
        let asset = item.asset
        Task { [weak self] in
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.requestedTimeToleranceBefore = .zero; gen.requestedTimeToleranceAfter = .zero
            var err: String? = nil
            do {
                let (cg, _) = try await gen.image(at: t)
                if !Self.writeJPEG(cg, to: dest) { err = L("写不进这个位置", "couldn't write the file") }
            } catch { err = error.localizedDescription }
            guard let self else { return }
            if let err { self.testLastFrame = nil; self.toast(L("没能保存画面：", "Couldn't save the frame: ") + err) }
            else { self.testLastFrame = dest; self.toast(L("画面已保存 → ", "Frame saved → ") + dest.deletingLastPathComponent().lastPathComponent + "/" + dest.lastPathComponent) }
        }
    }

    nonisolated static func writeJPEG(_ cg: CGImage, to url: URL) -> Bool {
        guard let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(d, cg, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
        return CGImageDestinationFinalize(d)
    }

    private func showSlowStart(_ e: RemoteEntry) {
        slowNote.stringValue = L("视频还在加载…大文件或网速慢时要等一会儿。", "Still loading… large videos can take a while to start.")
        slowButtons.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for b in actionButtons(e, primary: false) { slowButtons.addArrangedSubview(b) }
        slowBox.isHidden = false
    }

    /// Download… (+ Open in Google Drive on Drive)
    private func actionButtons(_ e: RemoteEntry, primary: Bool) -> [NSView] {
        guard let engine, let root else { return [] }
        var out: [NSView] = [CFButton(L("下载…", "Download…"), style: primary ? .primary : .secondary, size: .small, symbol: "arrow.down.circle") { [weak self] in
            self?.download(e)
        }]
        if engine.remote(named: root.remote)?.isDrive ?? false, let fid = e.fileID {
            let link = meta[fid]?.webViewLink ?? "https://drive.google.com/file/d/\(fid)/view"
            out.append(CFButton(L("在 Google Drive 中打开", "Open in Google Drive"), style: .secondary, size: .small, symbol: "safari") {
                if let u = URL(string: link) { NSWorkspace.shared.open(u) }
            })
        }
        return out
    }

    /// Why AVFoundation gave up, in words people understand (its own messages are terse and English-only)
    private func reason(for error: Error?) -> String {
        guard let ns = error as NSError? else { return L("macOS 打不开这个文件", "macOS couldn't open it") }
        if ns.domain == NSURLErrorDomain { return L("网络连接中断了", "the connection dropped") }
        if ns.domain == AVFoundationErrorDomain, let code = AVError.Code(rawValue: ns.code) {
            switch code {
            case .fileFormatNotRecognized, .decoderNotFound, .decoderTemporarilyUnavailable:
                return L("macOS 不支持这种视频格式", "macOS can't decode this format")
            case .fileFailedToParse, .decodeFailed:
                return L("文件可能已损坏或不完整", "the file looks damaged or incomplete")
            case .contentIsProtected, .contentIsNotAuthorized:
                return L("文件受保护", "the file is protected")
            default: break
            }
        }
        return L("macOS 打不开这个文件", "macOS couldn't open it")
    }

    private func videoFailed(_ e: RemoteEntry) {
        let why = reason(for: playerView.player?.currentItem?.error ?? playerView.player?.error)
        stopVideo()
        showFallback(e, note: L("这个视频没法在这里播放：\(why)。", "This video can't play here: \(why)."))
    }

    private func stopVideo() {
        watch?.invalidate(); watch = nil
        if let o = failObserver { NotificationCenter.default.removeObserver(o); failObserver = nil }
        if let o = endObserver { NotificationCenter.default.removeObserver(o); endObserver = nil }
        if let (p, tok) = timeObserver { p.removeTimeObserver(tok); timeObserver = nil }
        volumeObs.forEach { $0.invalidate() }; volumeObs = []
        playerView.player?.pause(); playerView.player = nil
        videoStarted = nil
        setVideoBar(false)
    }

    /// Poster (Drive's 2000 px thumbnail, or Quick Look for local remotes), resolution, duration, size + actions
    private func showFallback(_ e: RemoteEntry, note: String) {
        guard let engine, let root else { return }
        let token = loadToken
        spinner.stopAnimation(nil)
        playerView.isHidden = true
        slowBox.isHidden = true
        fbNote.stringValue = note + L("可以下载到本机，用剪辑软件打开。", " Download it and open it in your editing app.")
        fbImage.image = FileIcons.icon(for: e)
        fbButtons.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for b in actionButtons(e, primary: true) { fbButtons.addArrangedSubview(b) }
        fallback.isHidden = false
        Task { [weak self] in
            guard let self else { return }
            var img: NSImage? = nil
            if let fid = e.fileID, let link = self.meta[fid]?.thumbnailLink {
                img = await engine.driveThumbnail(remote: root.remote, fileID: fid, link: link, px: 2000)
            }
            if img == nil, let lp = await engine.localPath(remote: root.remote, path: e.path) {
                img = await ThumbnailStore.quickLook(path: lp, px: 1000)
            }
            guard token == self.loadToken, let img else { return }
            self.fbImage.image = img
        }
    }

    private func download(_ e: RemoteEntry) {
        guard let engine, let root else { return }
        let op = NSOpenPanel()
        op.canChooseDirectories = true; op.canChooseFiles = false; op.allowsMultipleSelection = false
        op.prompt = L("下载到这里", "Download here")
        guard op.runModal() == .OK, let dest = op.urls.first else { return }
        engine.addJob(sourceFs: "\(root.spec):\(e.path)", sourceLabel: e.name, destFs: dest.path, destLabel: dest.lastPathComponent,
                      direction: .download, isSingleFile: true)
        let msg = L("已加入下载队列 → ", "Queued for download → ") + dest.lastPathComponent
        if fallback.isHidden { toast(msg) } else { fbNote.stringValue = msg }
    }

    private func showIcon(_ e: RemoteEntry) { iconView.image = FileIcons.icon(for: e); iconView.isHidden = false }

    // MARK: Keys

    /// Every shortcut of the viewer (see "?" for the list). Returns false for keys it doesn't use.
    func handleKey(_ ev: NSEvent) -> Bool {
        guard ev.type == .keyDown else { return false }
        let mods = ev.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let cmd = mods.contains(.command), shift = mods.contains(.shift)
        if mods.contains(.control) || mods.contains(.option) { return false }
        let chars = ev.charactersIgnoringModifiers ?? ""
        let ch = chars.lowercased()
        let video = player != nil
        let photo = baseImage != nil && !zoomView.isHidden
        if cmd {
            switch ch {
            case "=", "+": if photo { zoomView.zoom(by: 1.25) }; return photo
            case "-", "_": if photo { zoomView.zoom(by: 0.8) }; return photo
            case "0": if photo { zoomView.fit() }; return photo
            case "e": if video { exportClip() }; return video
            case "s":
                if video { saveFrame() } else if index < items.count { download(items[index]) }
                return true
            case "i": toggleInfo(); return true
            default: return false
            }
        }
        switch ev.keyCode {
        case 49: close(); return true                                   // Space
        case 53:                                                        // Esc
            if overlay != nil { hideOverlay() }
            else if panel?.styleMask.contains(.fullScreen) == true { panel?.toggleFullScreen(nil) }
            else { close() }
            return true
        case 123, 124:                                                  // ← →
            let d = ev.keyCode == 123 ? -1 : 1
            if video {
                if shift { seekBy(Double(d) * 10) } else if isPlaying { seekBy(Double(d) * 5) } else { stepFrame(d) }
            } else { step(d) }
            return true
        case 125: step(1); return true                                  // ↓
        case 126: step(-1); return true                                 // ↑
        default: break
        }
        switch ch {
        case "?": toggleOverlay(); return true
        case "/" where shift: toggleOverlay(); return true
        case "k": if video { togglePlay() }; return video
        case "l": if video { playForward() }; return video
        case "j": if video { playReverse() }; return video
        case "i": if video { setIn() } else { toggleInfo() }; return true
        case "o": if video { setOut() }; return video
        case "x": if video { clearInOut() }; return video
        case "r": if photo { rotate(shift ? -1 : 1) }; return photo
        case "t": toggleFilm(); return true
        case "s": toggleStar(); return true
        case "p": toggleSlideshow(); return true
        case "f": panel?.toggleFullScreen(nil); return true
        default: return false
        }
    }

    // MARK: Test hooks (CLOUDFERRY_SELFTEST_PREVIEW / CLOUDFERRY_SELFTEST_VIEWER)

    struct TestState { var fallback: Bool; var ready: Bool; var buffering: Bool; var title: String; var note: String; var barInset: CGFloat; var buttons: [String] }
    var testState: TestState {
        TestState(fallback: !fallback.isHidden, ready: playerView.player?.currentItem?.status == .readyToPlay,
                  buffering: spinner.isHidden == false && playerView.player != nil && !playerView.isHidden,
                  title: titleLabel.stringValue, note: fbNote.stringValue, barInset: bar?.edgeInsets.left ?? 0,
                  buttons: fbButtons.arrangedSubviews.compactMap { ($0 as? NSButton)?.title.trimmingCharacters(in: .whitespaces) })
    }
    func testPreview(_ e: RemoteEntry) {
        guard let i = items.firstIndex(where: { $0.path == e.path }) else { return }
        index = i; load()
    }
    struct ZoomState { var hasImage: Bool; var fit: Bool; var magnification: CGFloat; var fitMagnification: CGFloat; var pixel: CGSize
                       var imagePixels: CGSize; var docSize: CGSize; var original: Bool; var loadingOriginal: Bool; var label: String; var scale: CGFloat }
    var testZoom: ZoomState {
        let img = zoomView.imageView.image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        return ZoomState(hasImage: baseImage != nil && !zoomView.isHidden, fit: zoomView.isFit, magnification: zoomView.magnification,
                         fitMagnification: zoomView.fitMagnification, pixel: zoomView.pixelSize,
                         imagePixels: img.map { CGSize(width: $0.width, height: $0.height) } ?? .zero,
                         docSize: zoomView.imageView.frame.size, original: showingOriginal, loadingOriginal: originalLoading,
                         label: zoomLabel.stringValue, scale: panel?.backingScaleFactor ?? 0)
    }
    func testToggleFitActual() { zoomView.toggleFitActual(at: nil) }
    /// As if Google Drive's thumbnail arrived, with the pixel size the listing had (.zero = none)
    func testShowDriveThumbnail(_ cg: CGImage, known: CGSize) {
        localFile = nil; fullPixel = known; rotation = 0
        showPhoto(driveThumbResult(cg), keepZoom: false)
    }
    func testAdoptDriveSize(_ s: CGSize) { adoptDriveSize(s) }
    var testFilm: (count: Int, current: Int, visible: Bool) { (film.count, film.current, !filmScroll.isHidden && (filmH?.constant ?? 0) > 0) }
    var testInfo: [String: String] { Dictionary(info.rows.map { ($0.id, $0.value) }, uniquingKeysWith: { a, _ in a }) }
    var testInfoPanelRows: Int { infoStack.arrangedSubviews.count }
    var testPlayer: AVPlayer? { player }
    var testFPS: Double { fps }
    var testTimecode: String { timecodeLabel.stringValue }
    var testInOut: (inPoint: Double?, outPoint: Double?, label: String) { (inPoint, outPoint, inOutLabel.stringValue) }
    var testExporting: Bool { exporting }
    var testToast: String { toastChip.isHidden ? "" : toastLabel.stringValue }
    var testToastCancellable: Bool { !toastChip.isHidden && !toastCancel.isHidden }
    func testCancelExport() { cancelExport() }
    var testOverlayShown: Bool { overlay != nil }
    var testVideoBarShown: Bool { !videoBar.isHidden && (videoH?.constant ?? 0) > 0 }
    var testTitle: String { titleLabel.stringValue }
    var testFullScreen: Bool? { fullScreenMoving ? nil : panel?.styleMask.contains(.fullScreen) == true }
    func testSetPanels(info: Bool, film: Bool) {
        Prefs.set(info, forKey: ViewerKeys.info); Prefs.set(film, forKey: ViewerKeys.film)
        applyInfo(); applyFilm()
    }
    func testSetSpeed(_ i: Int) { speedPopup.selectItem(at: i); speedChanged() }
    func testSetLoop(_ on: Bool) { loopCheck.state = on ? .on : .off; Prefs.set(on, forKey: ViewerKeys.loop) }
    func testSeek(_ t: Double) { seekTo(t) }
    /// Feeds a key to the same handler the panel uses
    @discardableResult
    func testKey(_ chars: String, code: UInt16, mods: NSEvent.ModifierFlags = []) -> Bool {
        guard let ev = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: panel?.windowNumber ?? 0, context: nil, characters: chars,
                                        charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) else { return false }
        return handleKey(ev)
    }
    /// Renders the panel's content (window background first, like the app's snapshot tool)
    func testRender(to url: URL) {
        guard let v = panel?.contentView else { return }
        v.layoutSubtreeIfNeeded()
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds), let out = v.bitmapImageRepForCachingDisplay(in: v.bounds),
              let ctx = NSGraphicsContext(bitmapImageRep: out) else { return }
        v.cacheDisplay(in: v.bounds, to: rep)
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = ctx
        (panel?.backgroundColor ?? .black).setFill(); NSRect(origin: .zero, size: v.bounds.size).fill()
        rep.draw(in: NSRect(origin: .zero, size: v.bounds.size), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        NSGraphicsContext.restoreGraphicsState()
        try? out.representation(using: .png, properties: [:])?.write(to: url)
    }
    /// The window as composited on screen (includes the video layer); falls back to testRender
    func testCapture(to url: URL) {
        if let p = panel, let img = captureOwnWindow(p),
           let data = NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:]) {
            try? data.write(to: url)
        } else { testRender(to: url) }
    }
}
