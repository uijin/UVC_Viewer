import AppKit
import Foundation
import IOSurface
import Network
import QuartzCore

// fpvOS's HUD, laid over the video it does not come with.
//
// The receiver draws its HUD on a display plane of its own and the camera's stream has none of
// it. fpvOS's `vrx-rtp osd` reads that plane on the VRX and sends what is drawn there: every
// other pixel, and only the runs that are not transparent. This listens for it on TCP and
// shows each picture in a layer above the video.
//
// One picture, little-endian: "FOSD", version 3, flags, 0, 0, width u16, height u16,
// number u32, payload bytes u32; then runs of row u16, column u16, pixels u16 and the pixels,
// four bytes each (blue, green, red, alpha, colour multiplied by alpha). A count with 0x8000
// set is that many pixels all alike, and one pixel follows instead of all of them.
//
// A row is cut into cells of 32 pixels and no run crosses from one into the next. Without a
// flag the picture is whole: what no run covers is transparent. Flag 2: it is the picture
// before, changed - a run of no pixels empties the cell that starts at its column, and the
// runs after it fill that cell again. Flag 1: no runs, nothing changed.
final class OSDOverlay {
    private let layer: CALayer
    private let port: UInt16
    private let queue = DispatchQueue(label: "fpv.osd.receive", qos: .userInitiated)
    private var listener: NWListener?
    private var connection: NWConnection?
    // The picture, in memory the display shares: a change writes the cells that changed and
    // nothing else. Handing the layer a new 8 MB image for every changed digit, several times
    // a second, held up the compositor and with it the video underneath.
    //
    // Two of them: the layer shows one while the next change is written to the other, which
    // first catches up with the change before (latest).
    private var surfaces: [IOSurface] = []
    private var showing = 0
    private var latest: (changes: Bool, runs: Data)?
    private var width = 0, height = 0
    private var received = 0, changed = 0
    private var reportedAt = 0.0
    // Read on the main thread to hide a HUD that stopped coming.
    private let lock = NSLock()
    private var lastPicture: Double?
    private var hasSender = false
    var enabled = true

    init(port: UInt16, layer: CALayer) {
        self.port = port
        self.layer = layer
        layer.contentsGravity = .resizeAspect
        layer.minificationFilter = .trilinear  // a window smaller than the HUD's 1920 pixels
        layer.isHidden = true
    }

    func start() {
        queue.async { [weak self] in self?.listen() }
    }

    func shutdown() {
        queue.sync {
            connection?.cancel()
            listener?.cancel()
            connection = nil
            listener = nil
        }
    }

    // Main thread, a few times a second: a HUD is shown while its pictures keep coming.
    func refresh() {
        lock.lock()
        let age = lastPicture.map { ProcessInfo.processInfo.systemUptime - $0 }
        lock.unlock()
        let show = enabled && (age.map { $0 < 3 } ?? false)
        if layer.isHidden == show {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.isHidden = !show
            CATransaction.commit()
        }
    }

    private func listen() {
        guard let endpoint = NWEndpoint.Port(rawValue: port) else { return }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        do {
            let made = try NWListener(using: parameters, on: endpoint)
            made.newConnectionHandler = { [weak self] new in self?.accept(new) }
            made.stateUpdateHandler = { [port] state in
                if case .failed(let error) = state {
                    fpvLog("UVC_Viewer OSD: cannot listen on TCP %d: %@", Int(port), "\(error)")
                }
            }
            made.start(queue: queue)
            listener = made
            fpvLog("UVC_Viewer OSD: waiting for fpvOS's HUD on TCP %d", Int(port))
        } catch {
            fpvLog("UVC_Viewer OSD: cannot listen on TCP %d: %@", Int(port), "\(error)")
        }
    }

    // A press for the receiver's menu, back along the HUD's connection: one byte, as fpvOS's
    // scripts/vrx-rtp/keys.go lists them. False: no sender is connected to take it.
    func send(key: UInt8) -> Bool {
        lock.lock()
        let connected = hasSender
        lock.unlock()
        guard connected else { return false }
        queue.async { [weak self] in
            self?.connection?.send(content: Data([key]), completion: .contentProcessed { _ in })
        }
        return true
    }

    // One sender at a time: a new one replaces the one before.
    private func accept(_ new: NWConnection) {
        connection?.cancel()
        connection = new
        setSender(true)
        width = 0  // its first picture is whole
        height = 0
        fpvLog("UVC_Viewer OSD: HUD from %@", "\(new.endpoint)")
        new.start(queue: queue)
        header(new)
    }

    private func header(_ from: NWConnection) {
        from.receive(minimumIncompleteLength: 20, maximumLength: 20) { [weak self] data, _, _, error in
            guard let self = self, from === self.connection else { return }
            guard let head = data, head.count == 20, error == nil else {
                self.ended(from, error)
                return
            }
            let bytes = [UInt8](head)
            guard bytes[0] == 0x46, bytes[1] == 0x4f, bytes[2] == 0x53, bytes[3] == 0x44, bytes[4] == 3
            else {
                fpvLog("UVC_Viewer OSD: not a HUD picture this version reads (fpvOS and UVC_Viewer must match), closing")
                from.cancel()
                return
            }
            let width = Int(bytes[8]) | Int(bytes[9]) << 8
            let height = Int(bytes[10]) | Int(bytes[11]) << 8
            let length =
                Int(bytes[16]) | Int(bytes[17]) << 8 | Int(bytes[18]) << 16 | Int(bytes[19]) << 24
            guard width > 0, height > 0, width <= 4096, height <= 4096, length <= width * height * 4 + height * width * 6
            else {
                fpvLog("UVC_Viewer OSD: a picture of impossible size, closing")
                from.cancel()
                return
            }
            if length == 0 {
                self.picture(flags: bytes[5], width: width, height: height, runs: Data())
                self.header(from)
            } else {
                self.runs(from, flags: bytes[5], width: width, height: height, length: length)
            }
        }
    }

    private func runs(_ from: NWConnection, flags: UInt8, width: Int, height: Int, length: Int) {
        from.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] data, _, _, error in
            guard let self = self, from === self.connection else { return }
            guard let payload = data, payload.count == length, error == nil else {
                self.ended(from, error)
                return
            }
            self.picture(flags: flags, width: width, height: height, runs: payload)
            self.header(from)
        }
    }

    private func ended(_ from: NWConnection, _ error: NWError?) {
        fpvLog("UVC_Viewer OSD: the HUD's sender went away%@", error.map { " (\($0))" } ?? "")
        from.cancel()
        if from === connection {
            connection = nil
            setSender(false)
        }
    }
    private func setSender(_ connected: Bool) {
        lock.lock()
        hasSender = connected
        lock.unlock()
    }

    private func picture(flags: UInt8, width: Int, height: Int, runs: Data) {
        let same = flags & 1 != 0
        let changes = flags & 2 != 0
        let now = ProcessInfo.processInfo.systemUptime
        received += 1
        defer {
            lock.lock()
            lastPicture = now
            lock.unlock()
            if now - reportedAt >= 5 {
                if reportedAt > 0 {
                    fpvLog(
                        "UVC_Viewer OSD: %d HUD pictures, %d of them new, in the last 5 s", received, changed)
                }
                reportedAt = now
                received = 0
                changed = 0
            }
        }
        if same { return }
        let known = surfaces.count == 2 && width == self.width && height == self.height
        // Changes to a picture this connection never sent: nothing to change.
        if changes && !known { return }
        if !known {
            self.width = width
            self.height = height
            latest = nil
            surfaces = (0..<2).compactMap { _ in
                IOSurface(properties: [
                    .width: width, .height: height, .bytesPerElement: 4,
                    .pixelFormat: kCVPixelFormatType_32BGRA,
                ])
            }
            guard surfaces.count == 2 else {
                fpvLog("UVC_Viewer OSD: no memory for a %d×%d HUD", width, height)
                surfaces = []
                return
            }
        }
        let next = surfaces[1 - showing]
        var valid = true
        // A whole picture needs nothing of what came before it.
        if changes, let before = latest { valid = apply(before.runs, whole: !before.changes, to: next) }
        valid = valid && apply(runs, whole: !changes, to: next)
        guard valid else {
            // Part of it was written. The sender starts again with a whole picture.
            fpvLog("UVC_Viewer OSD: a HUD picture with a run outside it, closing")
            connection?.cancel()
            connection = nil
            setSender(false)
            self.width = 0
            return
        }
        latest = (changes, runs)
        showing = 1 - showing
        changed += 1
        DispatchQueue.main.async { [layer] in
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.contents = next
            CATransaction.commit()
        }
    }

    // Writes one picture's runs into a surface. whole: what no run covers becomes transparent.
    private func apply(_ runs: Data, whole: Bool, to surface: IOSurface) -> Bool {
        let width = self.width, height = self.height
        surface.lock(options: [], seed: nil)
        defer { surface.unlock(options: [], seed: nil) }
        let base = surface.baseAddress
        let rowBytes = surface.bytesPerRow
        if whole { memset(base, 0, rowBytes * height) }
        var valid = true
        runs.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let source = raw.bindMemory(to: UInt8.self)
            var at = 0
            while at + 6 <= source.count {
                let y = Int(source[at]) | Int(source[at + 1]) << 8
                let x = Int(source[at + 2]) | Int(source[at + 3]) << 8
                var count = Int(source[at + 4]) | Int(source[at + 5]) << 8
                at += 6
                if count & 0x8000 != 0 {
                    // So many pixels like the one that follows: a menu's dim, mostly.
                    count &= 0x7fff
                    guard count > 0, y < height, x + count <= width, at + 4 <= source.count else {
                        valid = false
                        return
                    }
                    memset_pattern4(base + y * rowBytes + x * 4, source.baseAddress! + at, count * 4)
                    at += 4
                    continue
                }
                guard y < height, x + count <= width, at + count * 4 <= source.count else {
                    valid = false
                    return
                }
                if count == 0 {
                    // The cell that starts here is emptied.
                    memset(base + y * rowBytes + x * 4, 0, (min(x + 32, width) - x) * 4)
                    continue
                }
                memcpy(base + y * rowBytes + x * 4, source.baseAddress! + at, count * 4)
                at += count * 4
            }
            if at != source.count { valid = false }
        }
        return valid
    }
}
