import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

// QuadRF: an analog camera's picture a line at a time, not compressed, as
// `quadrf-ntsc-demod --line_udp HOST[:PORT]` sends it (QuadRF's sources/demos/ntsc_demod.cpp,
// at LineSender, has the layout; sources/demos/ntsc_lines_rx.py is a plain receiver of it).
// One UDP datagram is one line of one field, so a line can be on the screen a few
// milliseconds after the camera sent it, where a picture sent whole waits for its last line.
//
// Each datagram begins "QRFL", whose first byte cannot begin an RTP packet: RTPVideoSource
// hands over what begins so, and both kinds of sender can use the one port.
//
// The lines go into a picture kept here, each field line on two rows, and the picture is
// handed to the display layer as it stands: every few milliseconds while lines come in
// (the rows above the newest line are this field's, those below still the last one's), or
// with --line-fields only when a field is whole (no seam, and its top line a field older).
// A lost datagram leaves that line as the field before had it.
final class LineStream {
    private let display: AVSampleBufferDisplayLayer
    private let meter: FrameMeter
    private let wholeFields = CommandLine.arguments.contains("--line-fields")
    // The picture as received, Y0 Cb Y1 Cr, `width` pixels by twice `rows` lines.
    private var picture: [UInt8] = []
    private var width = 0, rows = 0
    private var pool: CVPixelBufferPool?
    private var format: CMVideoFormatDescription?
    private var field: UInt32?
    private var ended: UInt32?
    private var nextSequence: UInt32?
    private var unshown = false
    private var presentedAt = 0.0
    private(set) var lines = 0, lost = 0, fields = 0, presented = 0
    private var ageSum = 0, ageMax = 0

    init(display: AVSampleBufferDisplayLayer, meter: FrameMeter) {
        self.display = display
        self.meter = meter
    }

    var size: (width: Int, height: Int) { (width, rows * 2) }

    // A datagram that begins with the magic. False: not one of ours after all.
    func take(_ p: ArraySlice<UInt8>) -> Bool {
        let b = p.startIndex
        guard p.count >= 24, p[b] == 0x51, p[b + 1] == 0x52, p[b + 2] == 0x46, p[b + 3] == 0x4C,
            p[b + 4] == 1, p[b + 6] == 0
        else { return false }
        func u16(_ at: Int) -> Int { Int(p[b + at]) | Int(p[b + at + 1]) << 8 }
        func u32(_ at: Int) -> UInt32 {
            UInt32(p[b + at]) | UInt32(p[b + at + 1]) << 8 | UInt32(p[b + at + 2]) << 16
                | UInt32(p[b + at + 3]) << 24
        }
        let type = p[b + 5]
        let sequence = u32(8), number = u32(12)
        let row = u16(16), wide = u16(18), high = u16(20), age = u16(22)

        // Losses, by the datagram counter. A sender that started again is not a loss.
        if let expected = nextSequence, sequence != expected {
            let step = sequence &- expected
            if step < 100_000 { lost += Int(step) }
        }
        nextSequence = sequence &+ 1

        if let current = field, current != number { fieldEnded(current) }
        if field != number {
            field = number
            fields += 1
        }
        if type == 1 {
            fieldEnded(number)
            return true
        }
        guard type == 0, wide > 0, wide <= 1024, high > 0, high <= 1024, row < high,
            p.count == 24 + wide * 2
        else { return true }
        if wide != width || high != rows {
            width = wide
            rows = high
            // Black, in studio range: Y 16, Cb and Cr 128.
            picture = [UInt8](repeating: 0, count: wide * 2 * high * 2)
            for i in stride(from: 0, to: picture.count, by: 2) {
                picture[i] = 16
                picture[i + 1] = 128
            }
            pool = nil
            format = nil
        }
        let stride = width * 2
        p.withUnsafeBytes { source in
            picture.withUnsafeMutableBytes { target in
                let line = source.baseAddress! + 24
                memcpy(target.baseAddress! + (2 * row) * stride, line, stride)
                memcpy(target.baseAddress! + (2 * row + 1) * stride, line, stride)
            }
        }
        lines += 1
        unshown = true
        if age != 65535 {
            ageSum += age
            ageMax = max(ageMax, age)
        }
        return true
    }

    // A field is over: told by its end-of-field datagram, or by the next field's first line
    // when that datagram was lost. Counted once, as one picture delivered.
    private func fieldEnded(_ number: UInt32) {
        guard ended != number else { return }
        ended = number
        if unshown { present(wholeField: true) }
        if width > 0 { meter.delivered(width: Int32(width), height: Int32(rows * 2)) }
    }

    // After the datagrams waiting on the socket have been taken: show what has come, unless
    // that was done a moment ago. More often than the screen is drawn gains nothing.
    func flush() {
        guard unshown, !wholeFields else { return }
        if ProcessInfo.processInfo.systemUptime - presentedAt >= 0.004 { present(wholeField: false) }
    }

    // What the last 5 s were like, for the log; the counts start again.
    func report() -> String? {
        guard lines > 0 || lost > 0 else { return nil }
        let text = String(
            format:
                "%d lines of %d fields, %d datagrams lost, shown %d times, a line %.2f ms old when sent (at most %.2f)",
            lines, fields, lost, presented, Double(ageSum) / Double(max(lines, 1)) / 100,
            Double(ageMax) / 100)
        lines = 0
        lost = 0
        fields = 0
        presented = 0
        ageSum = 0
        ageMax = 0
        return text
    }

    private func present(wholeField: Bool) {
        if wholeFields && !wholeField { return }
        unshown = false
        presentedAt = ProcessInfo.processInfo.systemUptime
        guard width > 0, rows > 0 else { return }
        if pool == nil {
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_422YpCbCr8_yuvs,
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: rows * 2,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ]
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool)
        }
        var made: CVPixelBuffer?
        guard let pool = pool,
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &made) == kCVReturnSuccess,
            let pixels = made
        else { return }
        CVPixelBufferLockBaseAddress(pixels, [])
        if let base = CVPixelBufferGetBaseAddress(pixels) {
            let perRow = CVPixelBufferGetBytesPerRow(pixels), stride = width * 2
            picture.withUnsafeBytes { source in
                for row in 0..<(rows * 2) {
                    memcpy(base + row * perRow, source.baseAddress! + row * stride, stride)
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pixels, [])
        // An NTSC camera: BT.601 colour.
        CVBufferSetAttachment(
            pixels, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_601_4, .shouldPropagate)
        CVBufferSetAttachment(
            pixels, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_SMPTE_C, .shouldPropagate)
        CVBufferSetAttachment(
            pixels, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2,
            .shouldPropagate)
        if format == nil {
            CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault, imageBuffer: pixels, formatDescriptionOut: &format)
        }
        guard let format = format else { return }
        var timing = CMSampleTimingInfo(
            duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid)
        var sampleOut: CMSampleBuffer?
        guard
            CMSampleBufferCreateReadyWithImageBuffer(
                allocator: kCFAllocatorDefault, imageBuffer: pixels, formatDescription: format,
                sampleTiming: &timing, sampleBufferOut: &sampleOut) == noErr,
            let sample = sampleOut
        else { return }
        if let all = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
            CFArrayGetCount(all) > 0
        {
            let attachments = unsafeBitCast(CFArrayGetValueAtIndex(all, 0), to: CFMutableDictionary.self)
            // No playback clock: shown as soon as the screen is next drawn.
            CFDictionarySetValue(
                attachments, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        let renderer = display.sampleBufferRenderer
        if renderer.status == .failed { renderer.flush() }
        renderer.enqueue(sample)
        presented += 1
    }
}
