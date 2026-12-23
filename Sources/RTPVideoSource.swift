import AVFoundation
import CoreMedia
import Darwin
import Foundation

// fpvOS: the camera's own H.265 as RTP (RFC 7798, a dynamic payload type) on UDP, as fpvOS's
// scripts/vrx-hevc.py --recommended sends it from an Ascent VRX Pro to the port where
// QGroundControl would listen. Whole pictures go to the display layer, which decodes them and
// shows each at once: the sender has already paced them.
//
// Only what is known to be whole is shown. A lost packet drops its picture and everything up
// to the next keyframe, as a decoder would otherwise paint the damage over the following ones.
final class RTPVideoSource {
    let display = AVSampleBufferDisplayLayer()
    let meter = FrameMeter()
    var onState: ((String, Bool) -> Void)?  // main thread callback
    private let port: UInt16
    private let queue = DispatchQueue(label: "fpv.rtp.receive", qos: .userInteractive)
    private var descriptor: Int32 = -1
    private var reader: DispatchSourceRead?
    private var datagram = [UInt8](repeating: 0, count: 2048)
    private var lastState = ""

    // The stream's parameter sets (32 VPS, 33 SPS, 34 PPS) and the format made of them.
    private var parameterSets: [UInt8: Data] = [:]
    private var format: CMVideoFormatDescription?
    // The picture being collected: its NAL units, the one a fragmented unit is being put
    // together into, and whether it can be shown.
    private var units: [Data] = []
    private var fragment: Data?
    private var keyframe = false
    private var damaged = false
    private var stamp: UInt32?
    private var nextSequence: UInt16?
    private var awaitingKeyframe = true
    // QuadRF's analog picture, a line to a datagram, on the same port (LineStream).
    private lazy var lineStream = LineStream(display: display, meter: meter)
    private var showingLines = false

    private var shown = 0, lostPackets = 0, skipped = 0
    private var reportedAt = 0.0
    // --rtp-dump PATH: every picture handed to the display, as an Annex B stream that
    // `ffmpeg -f hevc -i PATH` reads. For checking the receiver against another decoder.
    private var dump: FileHandle?

    init(port: UInt16, dumpTo path: String? = nil) {
        self.port = port
        display.videoGravity = .resizeAspect
        if let path = path, FileManager.default.createFile(atPath: path, contents: nil) {
            dump = FileHandle(forWritingAtPath: path)
        }
    }

    func start() {
        queue.async { [weak self] in self?.open() }
    }

    func shutdown() {
        queue.sync {
            reader?.cancel()
            reader = nil
        }
    }

    private func publish(_ message: String, running: Bool) {
        let key = "\(running):\(message)"
        guard key != lastState else { return }
        lastState = key
        fpvLog("UVC_Viewer: %@", message)
        DispatchQueue.main.async { [weak self] in self?.onState?(message, running) }
    }

    private func open() {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else {
            publish("Cannot open a UDP socket: \(String(cString: strerror(errno)))", running: false)
            return
        }
        // A keyframe is some 70 kB and arrives as one burst of datagrams.
        var size: Int32 = 4 << 20
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = 0  // any address: the VRX sends to this Mac's USB network address
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            let reason = String(cString: strerror(errno))
            close(fd)
            publish(
                "Cannot listen on UDP \(port): \(reason). Quit QGroundControl or another viewer using it",
                running: false)
            return
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        descriptor = fd
        meter.reset(enabled: true)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.drain() }
        source.setCancelHandler { close(fd) }
        reader = source
        source.resume()
        publish(
            "Waiting for fpvOS video on UDP \(port) — run scripts/vrx-hevc.py --recommended",
            running: true)
    }

    private func drain() {
        while true {
            let count = datagram.withUnsafeMutableBytes { recv(descriptor, $0.baseAddress, $0.count, 0) }
            if count <= 0 { break }
            packet(datagram[0..<count])
        }
        lineStream.flush()
        let now = ProcessInfo.processInfo.systemUptime
        if now - reportedAt >= 5 {
            if reportedAt > 0 {
                fpvLog(
                    "UVC_Viewer RTP: %d pictures shown, %d skipped, %d packets lost in the last 5 s",
                    shown, skipped, lostPackets)
            }
            if let text = lineStream.report() { fpvLog("UVC_Viewer lines: %@", text) }
            reportedAt = now
            shown = 0
            skipped = 0
            lostPackets = 0
        }
    }

    // The display layer takes one kind of picture at a time: when the sender changes between
    // H.265 and QuadRF's lines, what it holds of the other kind is let go.
    private func showing(lines: Bool) {
        if lines != showingLines {
            showingLines = lines
            display.sampleBufferRenderer.flush()
            awaitingKeyframe = true
            format = nil  // so that the H.265 stream is announced again when it is back
        }
        if lines, lineStream.size.width > 0 {
            publish(
                "QuadRF analog video, line by line, on UDP \(port): \(lineStream.size.width)×\(lineStream.size.height)",
                running: true)
        }
    }

    private func packet(_ p: ArraySlice<UInt8>) {
        let base = p.startIndex
        // "Q": not an RTP packet, whose first byte is 0x80 to 0xBF.
        if p.count >= 24, p[base] == 0x51 {
            if lineStream.take(p) { showing(lines: true) }
            return
        }
        // Any dynamic payload type: which one stands for H.265 is the sender's choice. fpvOS
        // sends 96, OpenIPC's stream as wfb-ng passes it on 97.
        guard p.count >= 14, p[base] >> 6 == 2, (96...127).contains(p[base + 1] & 0x7f) else { return }
        var offset = 12 + 4 * Int(p[base] & 0x0f)
        if p[base] & 0x10 != 0 {  // a header extension
            guard p.count >= offset + 4 else { return }
            offset += 4 + 4 * (Int(p[base + offset + 2]) << 8 | Int(p[base + offset + 3]))
        }
        var end = p.count
        if p[base] & 0x20 != 0 { end -= Int(p[base + end - 1]) }  // padding
        guard end - offset >= 2 else { return }
        showing(lines: false)
        let marker = p[base + 1] & 0x80 != 0
        let sequence = UInt16(p[base + 2]) << 8 | UInt16(p[base + 3])
        let time =
            UInt32(p[base + 4]) << 24 | UInt32(p[base + 5]) << 16 | UInt32(p[base + 6]) << 8
            | UInt32(p[base + 7])
        let gap = nextSequence != nil && nextSequence != sequence
        nextSequence = sequence &+ 1
        if gap {
            // Something is missing: of this picture, or whole pictures the next ones refer to.
            lostPackets += 1
            awaitingKeyframe = true
        }
        if time != stamp {
            // A new picture. One left unfinished lost its last packets.
            if !units.isEmpty || fragment != nil { skipped += 1 }
            units.removeAll(keepingCapacity: true)
            fragment = nil
            keyframe = false
            damaged = false
            stamp = time
        } else if gap {
            damaged = true
            fragment = nil
        }
        unpack(p[(base + offset)..<(base + end)])
        if marker { finish() }
    }

    // RFC 7798: a NAL unit by itself, several in one packet (AP), or one over several (FU).
    private func unpack(_ payload: ArraySlice<UInt8>) {
        let first = payload.startIndex
        switch (payload[first] >> 1) & 0x3f {
        case 49:
            guard payload.count >= 3 else {
                damaged = true
                return
            }
            let fu = payload[first + 2]
            if fu & 0x80 != 0 {
                var unit = Data(capacity: 4096)
                unit.append((payload[first] & 0x81) | ((fu & 0x3f) << 1))
                unit.append(payload[first + 1])
                unit.append(contentsOf: payload[(first + 3)...])
                fragment = unit
            } else if fragment != nil {
                fragment!.append(contentsOf: payload[(first + 3)...])
            } else {
                damaged = true  // its start was lost
            }
            if fu & 0x40 != 0, let unit = fragment {
                fragment = nil
                take(unit)
            }
        case 48:
            var at = first + 2
            while at + 2 <= payload.endIndex {
                let length = Int(payload[at]) << 8 | Int(payload[at + 1])
                at += 2
                guard length > 0, at + length <= payload.endIndex else {
                    damaged = true
                    return
                }
                take(Data(payload[at..<(at + length)]))
                at += length
            }
        default:
            take(Data(payload))
        }
    }

    private func take(_ unit: Data) {
        guard unit.count >= 2 else { return }
        let type = (unit[unit.startIndex] >> 1) & 0x3f
        switch type {
        case 32, 33, 34:
            if parameterSets[type] != unit {
                parameterSets[type] = unit
                format = nil
            }
        case 0...31:
            // The picture's first slice says so. Without it the start was lost.
            if units.isEmpty && (unit.count < 3 || unit[unit.startIndex + 2] & 0x80 == 0) {
                damaged = true
            }
            if (16...21).contains(type) { keyframe = true }
            units.append(unit)
        default:
            break  // SEI and delimiters: not needed to decode
        }
    }

    // The picture's last packet came.
    private func finish() {
        defer {
            units.removeAll(keepingCapacity: true)
            fragment = nil
            damaged = false
        }
        guard !units.isEmpty else { return }
        guard !damaged, fragment == nil, !awaitingKeyframe || keyframe else {
            if damaged || fragment != nil { awaitingKeyframe = true }
            skipped += 1
            return
        }
        if format == nil { format = makeFormat() }
        guard let format = format, show(units, format: format) else {
            awaitingKeyframe = true
            skipped += 1
            return
        }
        awaitingKeyframe = false
        shown += 1
        if let dump = dump {
            var stream = Data()
            let sets = keyframe ? [32, 33, 34].compactMap { parameterSets[$0] } : []
            for unit in sets + units {
                stream.append(contentsOf: [0, 0, 0, 1])
                stream.append(unit)
            }
            dump.write(stream)
        }
        let size = CMVideoFormatDescriptionGetDimensions(format)
        meter.delivered(width: size.width, height: size.height)
    }

    private func makeFormat() -> CMVideoFormatDescription? {
        guard let vps = parameterSets[32], let sps = parameterSets[33], let pps = parameterSets[34]
        else { return nil }
        let sets = [[UInt8](vps), [UInt8](sps), [UInt8](pps)]
        var made: CMFormatDescription?
        let status = sets[0].withUnsafeBufferPointer { a in
            sets[1].withUnsafeBufferPointer { b in
                sets[2].withUnsafeBufferPointer { c -> OSStatus in
                    let pointers = [a.baseAddress!, b.baseAddress!, c.baseAddress!]
                    let sizes = [a.count, b.count, c.count]
                    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault, parameterSetCount: 3,
                        parameterSetPointers: pointers, parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &made)
                }
            }
        }
        guard status == noErr, let format = made else {
            fpvLog("UVC_Viewer RTP: the stream's parameter sets are not usable (%d)", status)
            return nil
        }
        let size = CMVideoFormatDescriptionGetDimensions(format)
        publish("fpvOS H.265 on UDP \(port): \(size.width)×\(size.height)", running: true)
        return format
    }

    // One picture to the display layer: its NAL units, each behind its length.
    private func show(_ units: [Data], format: CMVideoFormatDescription) -> Bool {
        let renderer = display.sampleBufferRenderer
        if renderer.status == .failed {
            fpvLog(
                "UVC_Viewer RTP: the decoder stopped (%@), starting again",
                renderer.error.map { "\($0)" } ?? "no reason given")
            renderer.flush()
            if !keyframe { return false }
        }
        var total = 0
        for unit in units { total += 4 + unit.count }
        var block: CMBlockBuffer?
        guard
            CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: total,
                blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                dataLength: total, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
                == noErr, let block = block
        else { return false }
        var at = 0
        for unit in units {
            var length = UInt32(unit.count).bigEndian
            guard
                CMBlockBufferReplaceDataBytes(
                    with: &length, blockBuffer: block, offsetIntoDestination: at, dataLength: 4) == noErr
            else { return false }
            let copied = unit.withUnsafeBytes {
                CMBlockBufferReplaceDataBytes(
                    with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: at + 4,
                    dataLength: unit.count)
            }
            guard copied == noErr else { return false }
            at += 4 + unit.count
        }
        var timing = CMSampleTimingInfo(
            duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid)
        var size = total
        var made: CMSampleBuffer?
        guard
            CMSampleBufferCreateReady(
                allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &made) == noErr,
            let sample = made
        else { return false }
        if let all = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
            CFArrayGetCount(all) > 0
        {
            let attachments = unsafeBitCast(CFArrayGetValueAtIndex(all, 0), to: CFMutableDictionary.self)
            func set(_ key: CFString, _ value: CFBoolean) {
                CFDictionarySetValue(
                    attachments, Unmanaged.passUnretained(key).toOpaque(),
                    Unmanaged.passUnretained(value).toOpaque())
            }
            // No playback clock: each picture is shown as soon as it is decoded.
            set(kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue)
            set(kCMSampleAttachmentKey_NotSync, keyframe ? kCFBooleanFalse : kCFBooleanTrue)
        }
        renderer.enqueue(sample)
        return true
    }
}
