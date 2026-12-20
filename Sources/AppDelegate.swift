import AVFoundation
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow!
    private var controller: CaptureController!
    // fpvOS's H.265 over RTP in place of the UVC camera: from the start with --rtp [PORT],
    // and by switching (M). One source runs at a time; this one is made anew for each use,
    // and the capture controller is stopped meanwhile.
    private var network: RTPVideoSource?
    private var osd: OSDOverlay?
    private var rtpPort: UInt16 = 5600
    private var osdPort: UInt16 = 5602  // 0: no HUD
    private var rtpDump: String?
    private var fpvInUse: Bool?  // nil until the first source is started
    // K: the keys below go to the receiver, for its menu, in place of its own buttons. Off
    // until asked for: a key touched in flight must not open a menu over the video.
    private var receiverKeys = false
    // By the key's place on the keyboard, not its letter: an input method changes the letter.
    private static let receiverKey: [UInt16: (byte: UInt8, repeats: Bool)] = [
        13: (UInt8(ascii: "u"), true), 1: (UInt8(ascii: "d"), true),  // W S
        0: (UInt8(ascii: "l"), true), 2: (UInt8(ascii: "r"), true),  // A D
        14: (UInt8(ascii: "e"), false),  // E: OK
        12: (UInt8(ascii: "b"), false),  // Q: back
        15: (UInt8(ascii: "c"), false),  // R: REC
    ]
    private lazy var cameraLayer = PreviewView.captureLayer(session: controller.session)
    private var sources: NSSegmentedControl!
    private var reconnect: NSButton!
    private var meter: FrameMeter { network?.meter ?? controller.meter }
    private var preview: PreviewView!
    private var controls: NSStackView!
    private var modes: NSSegmentedControl!
    private let stateLabel = NSTextField(labelWithString: "Starting…")
    private let meterLabel = NSTextField(labelWithString: "FPS —")
    private let warning = NSTextField(wrappingLabelWithString: "Waiting for video…")
    private var timer: Timer?
    private var running = false
    private var state = "Starting…"
    private var selectedMode: Mode = .fast
    private var hideControls = false
    private var keyMonitor: Any?
    private let toast = NSTextField(labelWithString: "")
    private var toastHide: DispatchWorkItem?
    private var savedFrames: [URL] = []
    // In-app saved-frame viewer, overlaid on the (still running) live preview.
    private let frameViewer = NSView()
    private let frameImage = NSImageView()
    private let frameCaption = NSTextField(labelWithString: "")
    private var lastFrameButton: NSButton!
    private var browse: [URL] = []
    private var browseIndex = 0
    // Held from launch to quit: live video with no keyboard or mouse use must not
    // let the display dim or sleep, nor the app be slowed as idle.
    private var awake: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        awake = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleDisplaySleepDisabled], reason: "Showing live video")
        let args = CommandLine.arguments
        func value(_ key: String) -> String? {
            guard let i = args.firstIndex(of: key), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        rtpPort = value("--rtp").flatMap { UInt16($0) } ?? 5600
        osdPort = value("--osd-port").flatMap { UInt16($0) } ?? 5602
        rtpDump = value("--rtp-dump")
        controller = CaptureController(
            deviceID: value("--device-id"), deviceName: value("--device-name"),
            settleSeconds: value("--settle-seconds").flatMap(Double.init) ?? 20)
        if let dir = value("--frames-dir") {
            controller.meter.lastFrame.directory = URL(
                fileURLWithPath: (dir as NSString).expandingTildeInPath, isDirectory: true)
        }
        makeWindow()
        makeMenu()
        updateLastFrameButton()
        // A source that was switched away from may still have a message on its way.
        controller.onState = { [weak self] message, running in
            guard let self = self, self.network == nil else { return }
            self.stateChanged(message, running)
        }
        controller.meter.lastFrame.onSaved = { [weak self] urls in self?.lastFrameSaved(urls) }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self, event.window === self.window,
                event.modifierFlags.intersection([.command, .control, .option]).isEmpty
            else { return event }
            if !self.frameViewer.isHidden {
                switch event.keyCode {
                case 53:
                    self.closeFrameViewer()
                    return nil  // Esc
                case 123:
                    self.stepFrame(-1)
                    return nil  // ← newer
                case 124:
                    self.stepFrame(1)
                    return nil  // → older
                default: break
                }
            }
            if self.receiverKeys, let key = AppDelegate.receiverKey[event.keyCode] {
                // A held direction repeats, as on the receiver's own buttons; nothing else does.
                if !event.isARepeat || key.repeats, self.osd?.send(key: key.byte) != true {
                    self.showToast("No HUD connection — run scripts/vrx-hevc.py with --osd")
                }
                return nil
            }
            switch event.keyCode {
            case 3:  // F
                self.fullscreen()
                return nil
            case 4:  // H
                self.toggleControls()
                return nil
            case 37:  // L
                self.toggleFrameViewer()
                return nil
            case 46:  // M
                self.switchSource()
                return nil
            case 40:  // K
                self.toggleReceiverKeys()
                return nil
            case 31:  // O
                guard let osd = self.osd else { return event }
                osd.enabled.toggle()
                osd.refresh()
                self.showToast(osd.enabled ? "HUD on" : "HUD off")
                return nil
            default: return event
            }
        }
        let uiTimer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(uiTimer, forMode: .common)
        timer = uiTimer
        window.makeKeyAndOrderFront(nil)
        if !args.contains("--no-activate") { NSApp.activate(ignoringOtherApps: true) }
        use(fpv: args.contains("--rtp"))
    }
    private func stateChanged(_ message: String, _ running: Bool) {
        state = message
        self.running = running
        refresh()
    }
    @objc private func switchSource() { use(fpv: network == nil) }
    @objc private func toggleReceiverKeys() {
        guard fpvInUse == true else {
            showToast("Receiver keys are for the fpvOS source (M)")
            return
        }
        receiverKeys.toggle()
        showToast(
            receiverKeys
                ? "Receiver keys on — WASD move · E OK · Q back · R record · K off" : "Receiver keys off")
        refresh()
    }
    @objc private func sourceChanged(_ sender: NSSegmentedControl) { use(fpv: sender.selectedSegment == 1) }
    // Stops the source that runs, if any, and starts the other. At launch neither runs.
    private func use(fpv: Bool) {
        guard fpvInUse != fpv else { return }
        if fpvInUse == true {
            osd?.shutdown()
            osd = nil
            network?.shutdown()
            network = nil
        } else if fpvInUse == false {
            controller.shutdown()
        }
        fpvInUse = fpv
        receiverKeys = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        preview.overlay.isHidden = true
        preview.overlay.contents = nil
        CATransaction.commit()
        running = false
        state = "Starting…"
        if fpv {
            let source = RTPVideoSource(port: rtpPort, dumpTo: rtpDump)
            rtpDump = nil  // the first use's pictures: another would write over them
            source.onState = { [weak self, weak source] message, running in
                guard let self = self, self.network === source else { return }
                self.stateChanged(message, running)
            }
            network = source
            preview.show(source.display)
            // fpvOS's HUD comes beside the video, on TCP (--osd-port, 0 for none).
            if osdPort != 0 {
                osd = OSDOverlay(port: osdPort, layer: preview.overlay)
                osd?.start()
            }
            source.start()
        } else {
            preview.show(cameraLayer)
            controller.start()
        }
        window.title = fpv ? "UVC_Viewer · fpvOS" : "UVC_Viewer · Caddx Ascent"
        sources.selectedSegment = fpv ? 1 : 0
        // The camera's modes and its USB connection: not the network stream's.
        modes.isHidden = fpv
        reconnect.isHidden = fpv
        refresh()
    }
    private func makeWindow() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.title = "UVC_Viewer"
        window.minSize = NSSize(width: 680, height: 360)
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.delegate = self
        window.center()
        let root = NSView()
        window.contentView = root
        preview = PreviewView(layer: cameraLayer)
        preview.setLive(false)
        sources = NSSegmentedControl(
            labels: ["Camera", "fpvOS"], trackingMode: .selectOne,
            target: self, action: #selector(sourceChanged(_:)))
        sources.toolTip = "USB camera, or fpvOS's video over the USB network (M)"
        modes = NSSegmentedControl(
            labels: Mode.allCases.map { $0.title }, trackingMode: .selectOne,
            target: self, action: #selector(modeChanged(_:)))
        modes.selectedSegment = 0
        reconnect = NSButton(title: "Reconnect", target: self, action: #selector(reconnectCamera))
        let full = NSButton(title: "Full Screen", target: self, action: #selector(fullscreen))
        lastFrameButton = NSButton(title: "Last Frame", target: self, action: #selector(toggleFrameViewer))
        lastFrameButton.imagePosition = .imageLeading
        lastFrameButton.imageScaling = .scaleProportionallyDown
        lastFrameButton.toolTip = "Show the last saved frame (L)"
        meterLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        meterLabel.setContentHuggingPriority(.required, for: .horizontal)
        stateLabel.font = .systemFont(ofSize: 11)
        stateLabel.textColor = .secondaryLabelColor
        stateLabel.lineBreakMode = .byTruncatingTail
        stateLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let spacer = NSView()
        let toolbar = NSStackView(views: [sources, modes, reconnect, full, lastFrameButton, spacer, meterLabel])
        toolbar.orientation = .horizontal
        toolbar.alignment = .centerY
        toolbar.spacing = 8
        toolbar.setHuggingPriority(.defaultLow, for: .horizontal)
        controls = NSStackView(views: [toolbar, stateLabel])
        controls.orientation = .vertical
        controls.alignment = .leading
        controls.spacing = 5
        controls.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        toolbar.widthAnchor.constraint(equalTo: controls.widthAnchor, constant: -24).isActive = true
        stateLabel.widthAnchor.constraint(equalTo: toolbar.widthAnchor).isActive = true
        let stack = NSStackView(views: [preview, controls])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        preview.setContentHuggingPriority(.defaultLow, for: .vertical)
        preview.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        controls.setContentHuggingPriority(.required, for: .vertical)
        controls.setContentCompressionResistancePriority(.required, for: .vertical)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            preview.widthAnchor.constraint(equalTo: stack.widthAnchor),
            controls.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        warning.textColor = .white
        warning.font = .systemFont(ofSize: 17, weight: .medium)
        warning.alignment = .center
        warning.maximumNumberOfLines = 0
        warning.translatesAutoresizingMaskIntoConstraints = false
        preview.addSubview(warning)
        NSLayoutConstraint.activate([
            warning.centerXAnchor.constraint(equalTo: preview.centerXAnchor),
            warning.centerYAnchor.constraint(equalTo: preview.centerYAnchor),
            warning.widthAnchor.constraint(lessThanOrEqualTo: preview.widthAnchor, multiplier: 0.85),
        ])
        frameViewer.wantsLayer = true
        frameViewer.layer?.backgroundColor = NSColor.black.cgColor
        frameViewer.isHidden = true
        frameViewer.translatesAutoresizingMaskIntoConstraints = false
        frameImage.imageScaling = .scaleProportionallyUpOrDown
        frameImage.translatesAutoresizingMaskIntoConstraints = false
        // The overlay must never size the preview: an NSImageView's intrinsic size follows its
        // image (1280×720, or zero when cleared), and at default priorities that collapsed the
        // preview to zero height inside the window's stack view.
        for axis in [NSLayoutConstraint.Orientation.horizontal, .vertical] {
            frameImage.setContentHuggingPriority(.init(1), for: axis)
            frameImage.setContentCompressionResistancePriority(.init(1), for: axis)
        }
        frameCaption.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        frameCaption.textColor = .white
        frameCaption.font = .systemFont(ofSize: 13, weight: .medium)
        frameCaption.alignment = .center
        frameCaption.lineBreakMode = .byTruncatingMiddle
        frameCaption.drawsBackground = true
        frameCaption.backgroundColor = NSColor.black.withAlphaComponent(0.6)
        frameCaption.translatesAutoresizingMaskIntoConstraints = false
        frameViewer.addSubview(frameImage)
        frameViewer.addSubview(frameCaption)
        preview.addSubview(frameViewer)
        NSLayoutConstraint.activate([
            frameViewer.leadingAnchor.constraint(equalTo: preview.leadingAnchor),
            frameViewer.trailingAnchor.constraint(equalTo: preview.trailingAnchor),
            frameViewer.topAnchor.constraint(equalTo: preview.topAnchor),
            frameViewer.bottomAnchor.constraint(equalTo: preview.bottomAnchor),
            frameImage.leadingAnchor.constraint(equalTo: frameViewer.leadingAnchor),
            frameImage.trailingAnchor.constraint(equalTo: frameViewer.trailingAnchor),
            frameImage.topAnchor.constraint(equalTo: frameViewer.topAnchor),
            frameImage.bottomAnchor.constraint(equalTo: frameViewer.bottomAnchor),
            frameCaption.leadingAnchor.constraint(equalTo: frameViewer.leadingAnchor),
            frameCaption.trailingAnchor.constraint(equalTo: frameViewer.trailingAnchor),
            frameCaption.bottomAnchor.constraint(equalTo: frameViewer.bottomAnchor, constant: -8),
        ])
        let doubleClick = NSClickGestureRecognizer(target: self, action: #selector(openFrameInPreview))
        doubleClick.numberOfClicksRequired = 2
        frameViewer.addGestureRecognizer(doubleClick)

        toast.addGestureRecognizer(
            NSClickGestureRecognizer(target: self, action: #selector(toggleFrameViewer)))
        toast.textColor = .white
        toast.font = .systemFont(ofSize: 15, weight: .semibold)
        toast.alignment = .center
        toast.maximumNumberOfLines = 2
        toast.drawsBackground = true
        toast.backgroundColor = NSColor.black.withAlphaComponent(0.65)
        toast.wantsLayer = true
        toast.layer?.cornerRadius = 8
        toast.layer?.masksToBounds = true
        toast.isHidden = true
        toast.translatesAutoresizingMaskIntoConstraints = false
        preview.addSubview(toast)
        NSLayoutConstraint.activate([
            toast.centerXAnchor.constraint(equalTo: preview.centerXAnchor),
            toast.topAnchor.constraint(equalTo: preview.topAnchor, constant: 24),
            toast.widthAnchor.constraint(lessThanOrEqualTo: preview.widthAnchor, multiplier: 0.85),
        ])
    }
    private func lastFrameSaved(_ urls: [URL]) {
        guard let first = urls.first else {
            showToast("Link lost — could not save the last frame (see Console)")
            return
        }
        savedFrames = urls
        updateLastFrameButton()
        if frameViewer.isHidden {
            showToast("Link lost — last frame saved · press L or click to view\n\(first.lastPathComponent)")
        } else {
            showBrowsed(reload: true)
        }
        refresh()
    }
    private func savedImages() -> [URL] {
        let dir = controller.meter.lastFrame.directory
        let files =
            (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        // Names embed "yyyy-MM-dd HH.mm.ss", so descending name order = newest event first,
        // each event's last frame before its "(1s before)" partner.
        return files.filter {
            $0.lastPathComponent.hasPrefix("Link lost ") && $0.pathExtension.lowercased() == "jpg"
        }
        .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }
    private func updateLastFrameButton() {
        let newest = savedImages().first
        lastFrameButton.isEnabled = newest != nil
        lastFrameButton.image = newest.flatMap { NSImage(contentsOf: $0) }.map { full in
            NSImage(size: NSSize(width: 32, height: 18), flipped: false) { rect in
                full.draw(in: rect)
                return true
            }
        }
    }
    @objc private func toggleFrameViewer() {
        if !frameViewer.isHidden {
            closeFrameViewer()
            return
        }
        guard showBrowsed(reload: true) else {
            showToast("No saved frames yet")
            return
        }
        frameViewer.isHidden = false
        toast.isHidden = true
        refresh()
    }
    private func closeFrameViewer() {
        frameViewer.isHidden = true
        frameImage.image = nil
        refresh()
    }
    private func stepFrame(_ delta: Int) {
        guard !browse.isEmpty else { return }
        browseIndex = min(max(browseIndex + delta, 0), browse.count - 1)
        showBrowsed()
    }
    @discardableResult private func showBrowsed(reload: Bool = false) -> Bool {
        if reload {
            browse = savedImages()
            browseIndex = 0
        }
        guard browse.indices.contains(browseIndex) else { return false }
        let url = browse[browseIndex]
        frameImage.image = NSImage(contentsOf: url)
        frameCaption.stringValue =
            "SAVED FRAME \(browseIndex + 1)/\(browse.count)  ·  \(url.deletingPathExtension().lastPathComponent)"
            + "  ·  ← newer  → older  ·  Esc / L: live  ·  double-click: Preview"
        return true
    }
    @objc private func openFrameInPreview() {
        guard !frameViewer.isHidden, browse.indices.contains(browseIndex) else { return }
        NSWorkspace.shared.open(browse[browseIndex])
    }
    private func showToast(_ text: String) {
        toast.stringValue = "  \(text.replacingOccurrences(of: "\n", with: "  \n  "))  "
        toast.isHidden = false
        toastHide?.cancel()
        let hide = DispatchWorkItem { [weak self] in self?.toast.isHidden = true }
        toastHide = hide
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: hide)
    }
    @objc private func showSavedFrames() {
        if !savedFrames.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(savedFrames)
        } else {
            let dir = controller.meter.lastFrame.directory
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            NSWorkspace.shared.open(dir)
        }
    }
    private func makeMenu() {
        let main = NSMenu()
        let app = NSMenuItem()
        main.addItem(app)
        let appMenu = NSMenu()
        app.submenu = appMenu
        appMenu.addItem(
            withTitle: "Quit UVC_Viewer", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let view = NSMenuItem()
        main.addItem(view)
        let viewMenu = NSMenu(title: "View")
        view.submenu = viewMenu
        func add(
            _ title: String, _ selector: Selector, _ key: String,
            _ modifiers: NSEvent.ModifierFlags = [.command]
        ) {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.target = self
            viewMenu.addItem(item)
        }
        add("720p / 60 FPS", #selector(selectFast), "1")
        add("1080p / 30 FPS", #selector(selectHD), "2")
        add("Reconnect camera", #selector(reconnectCamera), "r")
        add("Switch Between Camera and fpvOS", #selector(switchSource), "t")
        add("Send Keys to the fpvOS Receiver", #selector(toggleReceiverKeys), "k")
        viewMenu.addItem(.separator())
        add("Toggle Full Screen", #selector(fullscreen), "f", [.command, .control])
        add("Toggle Controls", #selector(toggleControls), "h", [.command, .shift])
        viewMenu.addItem(.separator())
        add("Show Last Frame", #selector(toggleFrameViewer), "l")
        add("Show Saved Frames in Finder", #selector(showSavedFrames), "s", [.command, .shift])
        NSApp.mainMenu = main
    }
    @objc private func modeChanged(_ sender: NSSegmentedControl) {
        if let mode = Mode(rawValue: sender.selectedSegment) { setMode(mode) }
    }
    @objc private func selectFast() { setMode(.fast) }
    @objc private func selectHD() { setMode(.hd) }
    private func setMode(_ mode: Mode) {
        guard network == nil, selectedMode != mode else { return }
        selectedMode = mode
        modes.selectedSegment = mode.rawValue
        running = false
        state = "Switching to \(mode.details)…"
        refresh()
        controller.select(mode)
    }
    @objc private func reconnectCamera() {
        guard network == nil else { return }
        running = false
        state = "Reconnecting…"
        refresh()
        controller.reconnect()
    }
    @objc private func fullscreen() { window.toggleFullScreen(nil) }
    @objc private func toggleControls() {
        hideControls.toggle()
        controls.isHidden = hideControls
    }
    func windowDidEnterFullScreen(_ notification: Notification) {
        hideControls = true
        controls.isHidden = true
    }
    func windowDidExitFullScreen(_ notification: Notification) {
        hideControls = false
        controls.isHidden = false
    }
    private func refresh() {
        osd?.refresh()
        let reading = meter.reading()
        let live = running && (reading.age.map { $0 < 0.75 } ?? false)
        let probeOnly = CommandLine.arguments.contains("--probe-only")
        preview.setLive(live && !probeOnly)
        warning.isHidden = (live && !probeOnly) || !frameViewer.isHidden
        if live && probeOnly {
            warning.stringValue = "PROBE MODE\nSamples received; preview intentionally disabled"
        } else if !live {
            warning.stringValue = running ? "NO LIVE FRAMES\n\(state)" : state
        }
        let fps = live ? reading.fps.map { String(format: "%.1f", $0) } ?? "—" : "—"
        let size = live ? "\(reading.width)×\(reading.height)  ·  " : ""
        meterLabel.stringValue = "\(size)\(fps) FPS  ·  drop \(reading.dropped)"
        var status = state
        if running && !live { status += " · No fresh frames" }
        if network == nil && live
            && (reading.width != selectedMode.width || reading.height != selectedMode.height)
        {
            status += " · WARNING: actual frame size differs"
        }
        if receiverKeys { status += " · RECEIVER KEYS ON (K)" }
        if let saved = savedFrames.first { status += " · Last frame: \(saved.lastPathComponent)" }
        stateLabel.stringValue = status
        stateLabel.toolTip = status
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        if let token = keyMonitor { NSEvent.removeMonitor(token) }
        osd?.shutdown()
        network?.shutdown()
        controller?.shutdown()
        awake.map(ProcessInfo.processInfo.endActivity)
    }
}
