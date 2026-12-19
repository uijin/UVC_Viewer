import AVFoundation
import Foundation

final class CaptureController {
    let session = AVCaptureSession()
    let meter = FrameMeter()
    var onState: ((String, Bool) -> Void)?  // main thread callback
    private let queue = DispatchQueue(label: "fpv.capture.session", qos: .userInitiated)
    private let sampleQueue = DispatchQueue(label: "fpv.capture.meter", qos: .userInitiated)
    private var output = AVCaptureVideoDataOutput()
    private var lockedDevice: AVCaptureDevice?
    private var mode: Mode = .fast
    private var observers: [NSObjectProtocol] = []
    private var retryTimer: DispatchSourceTimer?
    private var authorized = false, closing = false
    private var lastState = ""
    private let deviceID: String?
    private let deviceName: String?
    private var captureStartedAt: Double?
    private var reportedNoFrames = false
    private let settleSeconds: Double
    private var firstSeen: (id: String, at: Double)?  // fallback when USB enumeration time is unknown
    private var settleWake: DispatchWorkItem?
    private var runningMessage = ""

    init(deviceID: String?, deviceName: String?, settleSeconds: Double) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.settleSeconds = max(0, settleSeconds)
    }
    // How long the device has been on the bus; falls back to when this app first saw it.
    private func connectedAge(of device: AVCaptureDevice) -> Double {
        if let age = usbEnumerationAge(of: device) { return age }
        let now = ProcessInfo.processInfo.systemUptime
        if firstSeen?.id != device.uniqueID { firstSeen = (device.uniqueID, now) }
        return now - firstSeen!.at
    }
    // Also after shutdown(), when the app comes back from its fpvOS source.
    func start() {
        queue.sync {
            closing = false
            lastState = ""
        }
        let nc = NotificationCenter.default
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            observers.append(
                nc.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                    self?.queue.async { [weak self] in self?.reconcile() }
                })
        }
        observers.append(
            nc.addObserver(
                forName: AVCaptureSession.runtimeErrorNotification,
                object: session, queue: nil
            ) { [weak self] note in
                let error = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
                let detail =
                    error.map { "\($0.domain) code=\($0.code): \($0.localizedDescription)" }
                    ?? "Capture runtime error"
                fpvLog(
                    "UVC_Viewer runtime error: %@; userInfo=%@", detail, String(describing: error?.userInfo))
                let shown = error.map(describe) ?? detail
                self?.queue.async { [weak self] in
                    guard let self = self, !self.closing, self.authorized else { return }
                    self.stopCapture()
                    self.publish("Capture error: \(shown) — retrying", running: false)
                }
            })
        requestPermission()
    }
    private func requestPermission() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: permissionResult(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                self?.permissionResult(granted)
            }
        default: permissionResult(false)
        }
    }
    private func permissionResult(_ granted: Bool) {
        queue.async { [weak self] in
            guard let self = self, !self.closing else { return }
            self.authorized = granted
            if granted {
                self.reconcile()
                if self.retryTimer == nil {
                    let timer = DispatchSource.makeTimerSource(queue: self.queue)
                    timer.schedule(deadline: .now() + 3, repeating: .seconds(3), leeway: .milliseconds(250))
                    timer.setEventHandler { [weak self] in self?.reconcile() }
                    self.retryTimer = timer
                    timer.resume()
                }
            } else {
                self.publish(
                    "Camera access denied — System Settings → Privacy & Security → Camera", running: false)
            }
        }
    }
    func select(_ newMode: Mode) {
        queue.async { [weak self] in
            guard let self = self, !self.closing else { return }
            guard self.mode != newMode else { return }
            self.mode = newMode
            self.lastState = ""
            if self.authorized {
                self.stopCapture()
                self.reconcile()
            }
        }
    }
    func reconnect() {
        queue.async { [weak self] in
            guard let self = self, !self.closing else { return }
            self.lastState = ""
            self.stopCapture()
            if self.authorized { self.reconcile() } else { self.requestPermission() }
        }
    }
    func shutdown() {
        for token in observers { NotificationCenter.default.removeObserver(token) }
        observers.removeAll()
        queue.sync {
            closing = true
            retryTimer?.cancel()
            retryTimer = nil
            settleWake?.cancel()
            settleWake = nil
            stopCapture()
        }
    }
    private func publish(_ message: String, running: Bool) {
        let key = "\(running):\(message)"
        guard key != lastState else { return }
        lastState = key
        fpvLog("UVC_Viewer: %@", message)
        DispatchQueue.main.async { [weak self] in self?.onState?(message, running) }
    }
    private func findDevice() throws -> AVCaptureDevice? {
        let devices = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external], mediaType: .video,
            position: .unspecified
        ).devices.filter { $0.isConnected }
        let matches: [AVCaptureDevice]
        if let id = deviceID {
            matches = devices.filter { $0.uniqueID == id }
        } else if let name = deviceName {
            matches = devices.filter { $0.localizedName.caseInsensitiveCompare(name) == .orderedSame }
        } else {
            let named = devices.filter {
                $0.localizedName.localizedCaseInsensitiveContains("Caddx")
                    || $0.localizedName.localizedCaseInsensitiveContains("Ascent")
            }
            matches =
                named.isEmpty
                ? devices.filter { $0.localizedName.caseInsensitiveCompare("UVC Camera") == .orderedSame }
                : named
        }
        if matches.count > 1 {
            let list = matches.map { "\($0.localizedName): \($0.uniqueID)" }.joined(separator: "; ")
            throw CaptureError(message: "Multiple matching cameras. Use --device-id. \(list)")
        }
        return matches.first
    }
    private func reconcile() {
        guard authorized, !closing else { return }
        if let device = lockedDevice, device.isConnected, session.isRunning {
            // A VRX streamed before it finished booting sends mostly empty frames: a few
            // samples trickle in, so test for "no fresh frame", not "never any frame".
            let age = meter.reading().age
            let stalled =
                captureStartedAt.map { ProcessInfo.processInfo.systemUptime - $0 > 3 } == true
                && (age.map { $0 > 2 } ?? true)
            if stalled && !reportedNoFrames {
                reportedNoFrames = true
                fpvLog(
                    "UVC_Viewer: session running but no fresh samples; output connection=%@; settings=%@",
                    String(describing: output.connection(with: .video)),
                    String(describing: output.videoSettings))
                publish(
                    "\(device.localizedName) is sending no video — power-cycle the VRX (Reconnect can hang it)",
                    running: true)
            } else if !stalled && reportedNoFrames {
                reportedNoFrames = false
                publish(runningMessage, running: true)
            }
            return
        }
        if lockedDevice != nil || !session.inputs.isEmpty { stopCapture() }
        do {
            guard let device = try findDevice() else {
                firstSeen = nil
                publish("Waiting for Caddx / UVC Camera — connect USB", running: false)
                return
            }
            let remaining = settleSeconds - connectedAge(of: device)
            if remaining > 0 {
                publish(
                    "\(device.localizedName) connected — waiting for it to finish booting (~\(Int(remaining.rounded(.up))) s)",
                    running: false)
                settleWake?.cancel()
                let wake = DispatchWorkItem { [weak self] in self?.reconcile() }
                settleWake = wake
                queue.asyncAfter(deadline: .now() + remaining + 0.1, execute: wake)
                return
            }
            try configure(device: device)
        } catch {
            stopCapture()
            let ns = error as NSError
            fpvLog(
                "UVC_Viewer configure error: %@ code=%ld userInfo=%@", ns.domain, ns.code,
                String(describing: ns.userInfo))
            publish("\(ns.localizedDescription) [\(ns.domain): \(ns.code)]", running: false)
        }
    }
    private func configure(device: AVCaptureDevice) throws {
        // Match the requested native dimensions and FPS (allow UVC descriptor rounding).
        // Prefer 420v/NV12 video-range, exactly as reported by Ascent VRX Pro.
        let candidates = device.formats.sorted {
            let a =
                CMFormatDescriptionGetMediaSubType($0.formatDescription)
                == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            let b =
                CMFormatDescriptionGetMediaSubType($1.formatDescription)
                == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            return a && !b
        }
        var chosen: AVCaptureDevice.Format?
        var duration: CMTime = .invalid
        for format in candidates {
            let d = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard d.width == mode.width, d.height == mode.height else { continue }
            guard
                let range = format.videoSupportedFrameRateRanges.first(where: {
                    $0.minFrameRate <= mode.fps + 0.01 && $0.maxFrameRate >= mode.fps - 0.01
                })
            else { continue }
            // Fixed-rate UVC: use the device's exact advertised CMTime instead of 1/60.
            if abs(range.maxFrameRate - mode.fps) < 0.01 {
                duration = range.minFrameDuration
            } else if abs(range.minFrameRate - mode.fps) < 0.01 {
                duration = range.maxFrameDuration
            } else {
                duration = CMTime(value: 1, timescale: Int32(mode.fps))
            }
            chosen = format
            break
        }
        guard let format = chosen else {
            throw CaptureError(
                message: "\(device.localizedName) does not offer \(mode.details); select another mode")
        }
        let input = try AVCaptureDeviceInput(device: device)
        // Use a new output each time so a reconnect cannot retain stale settings.
        output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(meter, queue: sampleQueue)
        session.beginConfiguration()
        do {
            guard session.canAddInput(input) else { throw CaptureError(message: "Cannot add camera input") }
            session.addInput(input)
            // macOS: configure the native device before adding its video output.
            try device.lockForConfiguration()
            lockedDevice = device
            device.activeFormat = format
            device.activeVideoMinFrameDuration = duration
            device.activeVideoMaxFrameDuration = duration
            guard session.canAddOutput(output) else {
                throw CaptureError(message: "Cannot add frame meter output")
            }
            session.addOutput(output)
            let types = output.availableVideoPixelFormatTypes
            let native = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            let useDefault = CommandLine.arguments.contains("--default-pixel-format")
            if !useDefault && types.contains(native) {
                output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: native]
            } else {
                output.videoSettings = nil
            }
            fpvLog(
                "UVC_Viewer: requested %@; duration=%@; available pixel formats=%@; output settings=%@; usb age=%@",
                mode.details, String(describing: duration), String(describing: types),
                String(describing: output.videoSettings),
                usbEnumerationAge(of: device).map { String(format: "%.1f s", $0) } ?? "unknown")
        } catch {
            session.commitConfiguration()
            throw error
        }
        session.commitConfiguration()
        sampleQueue.sync { meter.reset(enabled: true) }
        captureStartedAt = ProcessInfo.processInfo.systemUptime
        reportedNoFrames = false
        session.startRunning()
        guard session.isRunning else {
            throw CaptureError(message: "Capture did not start — close QuickTime/OBS and retry")
        }
        let actual = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        let minSeconds = CMTimeGetSeconds(device.activeVideoMinFrameDuration)
        let maxSeconds = CMTimeGetSeconds(device.activeVideoMaxFrameDuration)
        let rate = minSeconds > 0 ? 1 / minSeconds : 0
        let minRate = maxSeconds > 0 ? 1 / maxSeconds : 0
        let matches =
            actual.width == mode.width && actual.height == mode.height && abs(rate - mode.fps) < 0.05
            && abs(minRate - mode.fps) < 0.05
        let actualString = String(format: "%d×%d @ %.2f FPS", actual.width, actual.height, rate)
        runningMessage =
            "\(device.localizedName) · \(actualString)\(matches ? "" : " · WARNING: mode differs from request")"
        publish(runningMessage, running: true)
    }
    private func stopCapture() {
        captureStartedAt = nil
        reportedNoFrames = false
        if session.isRunning { session.stopRunning() }
        output.setSampleBufferDelegate(nil, queue: nil)
        sampleQueue.sync { meter.reset(enabled: false) }
        lockedDevice?.unlockForConfiguration()
        lockedDevice = nil
        session.beginConfiguration()
        for input in session.inputs { session.removeInput(input) }
        for item in session.outputs { session.removeOutput(item) }
        session.commitConfiguration()
    }
}
