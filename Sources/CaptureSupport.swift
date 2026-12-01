import AVFoundation
import Foundation
import IOKit
import os

// NSLog text is redacted as <private> in the unified log; this keeps it readable in Console /
// `log show --predicate 'subsystem == "local.fpv.viewer"'`, and still prints to stderr.
private let viewerLog = Logger(subsystem: "local.fpv.viewer", category: "viewer")
func fpvLog(_ format: String, _ args: CVarArg...) {
    let text = String(format: format, arguments: args)
    viewerLog.notice("\(text, privacy: .public)")
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

// Native, preview-only FPV ground station. Build with build.sh on macOS 14+.
enum Mode: Int, CaseIterable {
    case fast = 0
    case hd = 1
    var width: Int32 { self == .fast ? 1280 : 1920 }
    var height: Int32 { self == .fast ? 720 : 1080 }
    var fps: Double { self == .fast ? 60 : 30 }
    var title: String { self == .fast ? "720p / 60" : "1080p / 30" }
    var details: String { "\(width)×\(height) @ \(Int(fps))" }
}

struct CaptureError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

// Seconds since the USB device behind an AVCaptureDevice was enumerated, or nil if unknown.
// UVC uniqueIDs look like "0x1000001d77a4a2": locationID (high 32 bits), VID, PID.
// IOUSBHostDevice "sessionID" is the mach_absolute_time of enumeration.
func usbEnumerationAge(of device: AVCaptureDevice) -> Double? {
    let id = device.uniqueID.lowercased()
    guard id.hasPrefix("0x"), let value = UInt64(id.dropFirst(2), radix: 16) else { return nil }
    let location = Int(value >> 32)
    let vid = Int((value >> 16) & 0xffff)
    let pid = Int(value & 0xffff)
    let match = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary
    match["idVendor"] = vid
    match["idProduct"] = pid
    var iterator: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &iterator) == KERN_SUCCESS else {
        return nil
    }
    defer { IOObjectRelease(iterator) }
    func property(_ service: io_service_t, _ key: String) -> NSNumber? {
        IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? NSNumber
    }
    var service = IOIteratorNext(iterator)
    while service != 0 {
        defer {
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        guard property(service, "locationID")?.intValue == location,
            let session = property(service, "sessionID")?.uint64Value
        else { continue }
        let now = mach_absolute_time()
        guard session <= now else { return nil }
        var timebase = mach_timebase_info()
        mach_timebase_info(&timebase)
        return Double(now - session) * Double(timebase.numer) / Double(timebase.denom) / 1e9
    }
    return nil
}

// The VRX enumerates on USB before its video pipeline is ready. Streaming in that window
// yields empty MJPEG frames, and the next stream start hangs the device's control endpoint
// (kIOReturnNotResponding / kIOReturnTimeout) until the VRX is power-cycled.
func describe(_ error: NSError) -> String {
    let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
    if let code = underlying?.code, code == -536_870_163 || code == -536_870_186 {
        return
            "Camera is not responding on USB (it hung) — power-cycle the VRX; it will reconnect automatically"
    }
    return "\(error.domain) code=\(error.code): \(error.localizedDescription)"
}
