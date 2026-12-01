import AVFoundation
import CoreImage
import Foundation
import ImageIO

extension CVPixelBuffer {
    // Independent copy, so a frame can be kept without holding the capture pool's buffer.
    func deepCopy() -> CVPixelBuffer? {
        var out: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary
        guard
            CVPixelBufferCreate(
                nil, CVPixelBufferGetWidth(self), CVPixelBufferGetHeight(self),
                CVPixelBufferGetPixelFormatType(self), attrs, &out) == kCVReturnSuccess,
            let copy = out
        else { return nil }
        CVPixelBufferLockBaseAddress(self, .readOnly)
        CVPixelBufferLockBaseAddress(copy, [])
        defer {
            CVPixelBufferUnlockBaseAddress(copy, [])
            CVPixelBufferUnlockBaseAddress(self, .readOnly)
        }
        func copyRows(
            _ src: UnsafeMutableRawPointer?, _ srcBPR: Int, _ dst: UnsafeMutableRawPointer?, _ dstBPR: Int,
            _ rows: Int
        ) {
            guard let src = src, let dst = dst else { return }
            for r in 0..<rows { memcpy(dst + r * dstBPR, src + r * srcBPR, min(srcBPR, dstBPR)) }
        }
        if CVPixelBufferIsPlanar(self) {
            for p in 0..<CVPixelBufferGetPlaneCount(self) {
                copyRows(
                    CVPixelBufferGetBaseAddressOfPlane(self, p), CVPixelBufferGetBytesPerRowOfPlane(self, p),
                    CVPixelBufferGetBaseAddressOfPlane(copy, p), CVPixelBufferGetBytesPerRowOfPlane(copy, p),
                    CVPixelBufferGetHeightOfPlane(self, p))
            }
        } else {
            copyRows(
                CVPixelBufferGetBaseAddress(self), CVPixelBufferGetBytesPerRow(self),
                CVPixelBufferGetBaseAddress(copy), CVPixelBufferGetBytesPerRow(copy),
                CVPixelBufferGetHeight(self))
        }
        CVBufferPropagateAttachments(self, copy)  // keep colour space / matrix
        return copy
    }
}

// Saves the last live drone frame when the VRX falls back to its splash / no-signal screen.
// Measured on Caddx Ascent VRX (720p60): splash frames are bit-identical (frame diff 0.00);
// live video never went below 0.22 over 4,750 frames, drone stationary (sensor noise + MJPEG).
// Runs on the sample queue only; reset() is called there too (via FrameMeter.reset).
final class LinkLossRecorder {
    static let liveThreshold = 0.10, staticThreshold = 0.05
    static let armFrames = 60  // ~1 s of live video before a loss counts
    static let staticFrames = 30  // ~0.5 s of identical frames = splash
    // A drone frame differs from the splash far more than this (scene vs. fixed artwork).
    // The first splash frame also differs a lot from the video before it, so it is counted
    // as "live"; candidates within this distance of the splash are rejected at save time.
    static let minSplashDistance = 6.0
    // "Last Frames" next to UVC_Viewer.app; ~/Pictures/FPV Viewer if that folder is not writable.
    static var defaultDirectory: URL {
        let appFolder = Bundle.main.bundleURL.deletingLastPathComponent()
        if FileManager.default.isWritableFile(atPath: appFolder.path) {
            return appFolder.appendingPathComponent("Last Frames", isDirectory: true)
        }
        return FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FPV Viewer", isDirectory: true)
    }
    var directory = LinkLossRecorder.defaultDirectory
    var onSaved: (([URL]) -> Void)?  // main thread
    private struct Frame {
        let t: Double
        let buffer: CVPixelBuffer
        let thumb: [UInt8]
    }
    private let w = 160, h = 90
    private var thumb: [UInt8] = [], prev: [UInt8] = []
    private var liveRun = 0, staticRun = 0, armed = false
    private var recent: [Frame] = []  // last 2 live frames (pool buffers retained, not copied)
    // Deep copies at ~4 Hz: the last 8 = ~2 s of video. Count-based, not time-based: the VRX sends
    // nothing for ~2 s after the drone powers off, which would otherwise age out every entry.
    private var history: [Frame] = []
    private let saveQueue = DispatchQueue(label: "fpv.lastframe.save", qos: .utility)
    private let ci = CIContext(options: [.cacheIntermediates: false])

    func reset() {
        prev = []
        liveRun = 0
        staticRun = 0
        armed = false
        recent.removeAll()
        history.removeAll()
    }
    private func distance(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var sum = 0
        for i in 0..<a.count { sum += abs(Int(a[i]) - Int(b[i])) }
        return Double(sum) / Double(a.count)
    }
    func process(_ pb: CVPixelBuffer, at t: Double) {
        guard sampleLuma(pb) else { return }
        defer { swap(&prev, &thumb) }
        guard prev.count == thumb.count else { return }
        let diff = distance(thumb, prev)
        if diff >= Self.liveThreshold {
            liveRun += 1
            staticRun = 0
            if liveRun >= Self.armFrames && !armed {
                armed = true
                fpvLog("UVC_Viewer: drone video detected; last-frame capture armed")
            }
            recent.append(Frame(t: t, buffer: pb, thumb: thumb))
            if recent.count > 2 { recent.removeFirst() }
            if armed, t - (history.last?.t ?? -1) >= 0.25, let copy = pb.deepCopy() {
                history.append(Frame(t: t, buffer: copy, thumb: thumb))
                if history.count > 8 { history.removeFirst() }
            }
        } else if diff < Self.staticThreshold {
            staticRun += 1
            liveRun = 0
            if armed && staticRun >= Self.staticFrames { save(splash: thumb) }
        }
    }
    private func sampleLuma(_ pb: CVPixelBuffer) -> Bool {
        if thumb.count != w * h { thumb = [UInt8](repeating: 0, count: w * h) }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let planar = CVPixelBufferIsPlanar(pb)
        guard let raw = planar ? CVPixelBufferGetBaseAddressOfPlane(pb, 0) : CVPixelBufferGetBaseAddress(pb)
        else { return false }
        let base = raw.assumingMemoryBound(to: UInt8.self)
        let width = planar ? CVPixelBufferGetWidthOfPlane(pb, 0) : CVPixelBufferGetWidth(pb)
        let height = planar ? CVPixelBufferGetHeightOfPlane(pb, 0) : CVPixelBufferGetHeight(pb)
        let bpr = planar ? CVPixelBufferGetBytesPerRowOfPlane(pb, 0) : CVPixelBufferGetBytesPerRow(pb)
        var step = 1
        var offset = 0  // where the luma (or green) byte sits
        if !planar {
            switch CVPixelBufferGetPixelFormatType(pb) {
            case kCVPixelFormatType_422YpCbCr8:
                step = 2
                offset = 1  // 2vuy (UYVY)
            case kCVPixelFormatType_422YpCbCr8_yuvs:
                step = 2
                offset = 0  // yuvs (YUY2)
            case kCVPixelFormatType_32BGRA:
                step = 4
                offset = 1
            case kCVPixelFormatType_32ARGB:
                step = 4
                offset = 2
            default: break
            }
        }
        let (tw, th) = (w, h)
        thumb.withUnsafeMutableBufferPointer { out in
            for y in 0..<th {
                let row = base + (y * height / th) * bpr
                for x in 0..<tw { out[y * tw + x] = row[(x * width / tw) * step + offset] }
            }
        }
        return true
    }
    private func save(splash: [UInt8]) {
        armed = false
        liveRun = 0
        // Newest first; drop frames that are really the splash (or a transition into it).
        let candidates = (recent + history).sorted { $0.t > $1.t }
        let scored = candidates.map { ($0, distance($0.thumb, splash)) }
        let video = scored.filter { $0.1 >= Self.minSplashDistance }.map(\.0)
        let newest = candidates.first?.t ?? 0
        fpvLog(
            "UVC_Viewer: link lost; candidates (age s, distance to splash): %@",
            scored.map { String(format: "%.2f/%.1f", newest - $0.0.t, $0.1) }.joined(separator: " "))
        recent.removeAll()
        history.removeAll()
        guard let chosen = video.first else {
            fpvLog("UVC_Viewer: no drone frame to save")
            return
        }
        let older = video.dropFirst()  // newest first: first match is the one closest to 1 s back
        let earlierFrame =
            older.first(where: { chosen.t - $0.t >= 0.9 }) ?? older.last(where: { chosen.t - $0.t >= 0.4 })
        let last = chosen.buffer
        let earlier = earlierFrame?.buffer
        let dir = directory
        let ci = ci
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let stamp = formatter.string(from: Date())
        saveQueue.async { [weak self] in
            var saved: [URL] = []
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let space = CGColorSpace(name: CGColorSpace.sRGB)!
                let options = [
                    CIImageRepresentationOption(
                        rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.92
                ]
                for (buffer, suffix) in [(last, ""), (earlier, " (1s before)")] {
                    guard let buffer = buffer,
                        let jpeg = ci.jpegRepresentation(
                            of: CIImage(cvPixelBuffer: buffer), colorSpace: space, options: options)
                    else { continue }
                    let url = dir.appendingPathComponent("Link lost \(stamp)\(suffix).jpg")
                    try jpeg.write(to: url)
                    saved.append(url)
                }
            } catch {
                fpvLog("UVC_Viewer: saving last frame failed: %@", String(describing: error))
            }
            fpvLog("UVC_Viewer: link lost; saved %@", saved.map(\.path).joined(separator: ", "))
            DispatchQueue.main.async { self?.onSaved?(saved) }
        }
    }
}
