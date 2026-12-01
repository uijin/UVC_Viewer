import AVFoundation
import AppKit
import QuartzCore

final class PreviewView: NSView {
    let preview: AVCaptureVideoPreviewLayer
    init(session: AVCaptureSession) {
        preview = AVCaptureVideoPreviewLayer()
        if !CommandLine.arguments.contains("--probe-only") { preview.session = session }
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        preview.videoGravity = .resizeAspect
        layer?.addSublayer(preview)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) not implemented") }
    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        preview.frame = bounds
        CATransaction.commit()
    }
    func setLive(_ live: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        preview.isHidden = !live
        CATransaction.commit()
    }
}
