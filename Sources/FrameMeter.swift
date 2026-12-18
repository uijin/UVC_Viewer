import AVFoundation
import Foundation

// Uses delivery times, not presentation timestamps or requested frame rate.
// Off the display path: the preview layer is fed separately. Per frame it reads a 160×90 luma
// sample for LinkLossRecorder; it retains two frames and copies ~4 frames/s only while live.
final class FrameMeter: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let lastFrame = LinkLossRecorder()
    struct Reading {
        let fps: Double?, age: Double?, width: Int32, height: Int32, dropped: Int
    }
    private let lock = NSLock()
    private var times: [Double] = []
    private var last: Double?
    private var width: Int32 = 0, height: Int32 = 0, dropped = 0
    private var enabled = false
    private func now() -> Double { ProcessInfo.processInfo.systemUptime }
    func reset(enabled: Bool) {
        lock.lock()
        defer { lock.unlock() }
        self.enabled = enabled
        times.removeAll(keepingCapacity: true)
        last = nil
        width = 0
        height = 0
        dropped = 0
        lastFrame.reset()  // callers run this on the sample queue
    }
    func captureOutput(
        _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let t = now()
        lock.lock()
        guard enabled else {
            lock.unlock()
            return
        }
        if let desc = CMSampleBufferGetFormatDescription(sampleBuffer) {
            let d = CMVideoFormatDescriptionGetDimensions(desc)
            width = d.width
            height = d.height
        }
        last = t
        times.append(t)
        while let first = times.first, t - first > 2.0 { times.removeFirst() }
        lock.unlock()
        if let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) { lastFrame.process(pixels, at: t) }
    }
    // A picture from a source that is not a capture output (RTPVideoSource). No pixels are
    // looked at: the last-frame recorder is for the UVC camera's splash screen.
    func delivered(width: Int32, height: Int32) {
        let t = now()
        lock.lock()
        defer { lock.unlock() }
        guard enabled else { return }
        self.width = width
        self.height = height
        last = t
        times.append(t)
        while let first = times.first, t - first > 2.0 { times.removeFirst() }
    }
    func captureOutput(
        _ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        lock.lock()
        defer { lock.unlock() }
        if enabled { dropped += 1 }
    }
    func reading() -> Reading {
        lock.lock()
        defer { lock.unlock() }
        let t = now()
        let age = last.map { max(0, t - $0) }
        let recent = times.filter { t - $0 <= 2.0 }
        var fps: Double?
        if let first = recent.first, let end = recent.last, end - first >= 0.5,
            let age = age, age < 0.5
        {
            fps = Double(recent.count - 1) / (end - first)
        }
        return Reading(fps: fps, age: age, width: width, height: height, dropped: dropped)
    }
}
