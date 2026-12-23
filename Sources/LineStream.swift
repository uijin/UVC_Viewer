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
// The lines go into a picture kept here, and the picture is handed to the display layer as
// it stands: every few milliseconds while lines come in (the rows above the newest line are
// this field's, those below still the last one's), or with --line-fields only when a field
// is whole (no seam, and its top line a field older). A lost datagram leaves that line as
// the field before had it.
//
// Interlace. A field is every other line of the picture, and the two fields are half a line
// apart. When the sender says which field a line is of, the line goes on that field's own
// rows (the upper field's on the even rows), and the row between two lines of a field is
// their average where the picture is moving, or, where neither field has moved and the other
// field's line carries detail, that line itself: text that an on-screen display puts on the
// same lines of both fields then stays where it is. This is what quadrf-ntsc-demod does for
// the pictures it sends whole (place_row, in ntsc_demod.cpp), line for line. Without the
// sender's word, or with --line-double, every line goes on two rows.
final class LineStream {
    private let display: AVSampleBufferDisplayLayer
    private let meter: FrameMeter
    private let wholeFields = CommandLine.arguments.contains("--line-fields")
    private let lineDouble = CommandLine.arguments.contains("--line-double")
    // --line-dump PATH: the picture as it stands at the end of every field, one after another
    // (width x twice the rows, Y0 Cb Y1 Cr), to check this against quadrf-ntsc-demod's own
    // pictures, which are made the same way.
    private var dump: FileHandle?
    // The picture as received, Y0 Cb Y1 Cr, `width` pixels by twice `rows` lines.
    private var picture: UnsafeMutablePointer<UInt8>?
    // Each field's last lines (0 upper, 1 lower), and for each pixel how much its brightness
    // differed from the same line one picture earlier.
    private var fieldRows: [UnsafeMutablePointer<UInt8>] = []
    private var fieldMoved: [UnsafeMutablePointer<UInt8>] = []
    private var difference: [Int32] = []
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
    // Under `still` a pixel has not moved, above `moving` it has; the other field's line is
    // detail when further than `detail` from the average of the lines either side of it,
    // none under `flat`. As in quadrf-ntsc-demod.
    private let still: Int32 = 20, moving: Int32 = 44, flat: Int32 = 12, detail: Int32 = 30

    init(display: AVSampleBufferDisplayLayer, meter: FrameMeter) {
        self.display = display
        self.meter = meter
        let arguments = CommandLine.arguments
        if let at = arguments.firstIndex(of: "--line-dump"), at + 1 < arguments.count,
            FileManager.default.createFile(atPath: arguments[at + 1], contents: nil)
        {
            dump = FileHandle(forWritingAtPath: arguments[at + 1])
        }
    }

    deinit { release() }

    var size: (width: Int, height: Int) { (width, rows * 2) }

    private func release() {
        picture?.deallocate()
        picture = nil
        for buffer in fieldRows + fieldMoved { buffer.deallocate() }
        fieldRows = []
        fieldMoved = []
    }

    private func resize(width wide: Int, rows high: Int) {
        release()
        width = wide
        rows = high
        let bytes = wide * 2 * high * 2
        let made = UnsafeMutablePointer<UInt8>.allocate(capacity: bytes)
        // Black, in studio range: Y 16, Cb and Cr 128.
        for i in stride(from: 0, to: bytes, by: 2) {
            made[i] = 16
            made[i + 1] = 128
        }
        picture = made
        for _ in 0..<2 {
            let lines = UnsafeMutablePointer<UInt8>.allocate(capacity: wide * 2 * high)
            lines.initialize(repeating: 0, count: wide * 2 * high)
            fieldRows.append(lines)
            let moved = UnsafeMutablePointer<UInt8>.allocate(capacity: wide * high)
            moved.initialize(repeating: 255, count: wide * high)  // nothing is known to be still yet
            fieldMoved.append(moved)
        }
        difference = [Int32](repeating: 0, count: wide + 4)
        pool = nil
        format = nil
    }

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
        let type = p[b + 5], flags = p[b + 7]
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
        guard type == 0, wide >= 2, wide <= 1024, wide % 2 == 0, high > 0, high <= 1024, row < high,
            p.count == 24 + wide * 2
        else { return true }
        if wide != width || high != rows { resize(width: wide, rows: high) }
        guard let picture = picture else { return true }
        let stride = width * 2
        let parityKnown = flags & 0x10 != 0 && !lineDouble
        let lower = flags & 0x20 != 0
        p.withUnsafeBytes { source in
            let line = source.baseAddress!.assumingMemoryBound(to: UInt8.self) + 24
            if parityKnown {
                place(line, row: row, field: lower ? 1 : 0, into: picture)
            } else {
                memcpy(picture + (2 * row) * stride, line, stride)
                memcpy(picture + (2 * row + 1) * stride, line, stride)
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

    // Line `r` of field `p` (0 upper, 1 lower) onto its own row, and the row above it.
    private func place(_ line: UnsafePointer<UInt8>, row r: Int, field p: Int, into picture: UnsafeMutablePointer<UInt8>) {
        let stride = width * 2
        let q = 1 - p
        let mine = fieldRows[p] + r * stride
        let moved = fieldMoved[p] + r * width
        // How much each pixel differs in brightness from this line one picture earlier, over
        // five pixels, so that noise on one pixel is not taken for movement.
        difference.withUnsafeMutableBufferPointer { d in
            for x in 0..<width { d[x + 2] = abs(Int32(line[2 * x]) - Int32(mine[2 * x])) }
            for x in 0..<width {
                moved[x] = UInt8(min(255, (d[x] + d[x + 1] + d[x + 2] + d[x + 3] + d[x + 4]) / 5))
            }
        }
        memcpy(mine, line, stride)
        let y = 2 * r + p
        memcpy(picture + y * stride, line, stride)
        // The row below is this line too until the next line of the field comes.
        if y + 1 < rows * 2 { memcpy(picture + (y + 1) * stride, line, stride) }
        guard y > 0 else { return }
        let between = picture + (y - 1) * stride
        if r == 0 {
            memcpy(between, line, stride)
            return
        }
        // Row y - 1 is the other field's line r (the upper field's, when this is the lower) or r - 1.
        let ro = p == 1 ? r : r - 1
        let above = fieldRows[p] + (r - 1) * stride
        let other = fieldRows[q] + ro * stride
        let movedAbove = fieldMoved[p] + (r - 1) * width
        let movedOther = fieldMoved[q] + ro * width
        var x = 0
        while x < width {
            var m = max(max(Int32(movedAbove[x]), Int32(moved[x])), Int32(movedOther[x]))
            m = max(m, max(max(Int32(movedAbove[x + 1]), Int32(moved[x + 1])), Int32(movedOther[x + 1])))
            // 0: still, the other field's line; 256: moving, the average.
            var w = min(max((m - still) * 256 / (moving - still), 0), 256)
            // Where the other field's line says nothing the average does not, the average:
            // it carries half the noise.
            let a0 = (Int32(above[2 * x]) + Int32(mine[2 * x]) + 1) >> 1
            let a1 = (Int32(above[2 * x + 2]) + Int32(mine[2 * x + 2]) + 1) >> 1
            let far = max(abs(Int32(other[2 * x]) - a0), abs(Int32(other[2 * x + 2]) - a1))
            let keep = min(max((far - flat) * 256 / (detail - flat), 0), 256)
            w = 256 - (((256 - w) * keep) >> 8)  // (Swift shifts before it multiplies)
            for k in 0..<4 {
                let average = (Int32(above[2 * x + k]) + Int32(mine[2 * x + k]) + 1) >> 1
                between[2 * x + k] = UInt8((average * w + Int32(other[2 * x + k]) * (256 - w) + 128) >> 8)
            }
            x += 2
        }
    }

    // A field is over: told by its end-of-field datagram, or by the next field's first line
    // when that datagram was lost. Counted once, as one picture delivered.
    private func fieldEnded(_ number: UInt32) {
        guard ended != number else { return }
        ended = number
        if unshown { present(wholeField: true) }
        if width > 0 { meter.delivered(width: Int32(width), height: Int32(rows * 2)) }
        if let dump = dump, let picture = picture {
            dump.write(Data(bytes: picture, count: width * 2 * rows * 2))
        }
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
        guard width > 0, rows > 0, let picture = picture else { return }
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
            for row in 0..<(rows * 2) {
                memcpy(base + row * perRow, picture + row * stride, stride)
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
