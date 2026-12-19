import AVFoundation
import AppKit
import QuartzCore

final class PreviewView: NSView {
    private var preview: CALayer
    // Above the video and below the view's labels: fpvOS's HUD (OSDOverlay). It stays when
    // the video is hidden for want of fresh pictures, as the receiver's own screen does.
    let overlay = CALayer()
    // The layer that shows what a capture session takes from the UVC camera.
    static func captureLayer(session: AVCaptureSession) -> CALayer {
        let capture = AVCaptureVideoPreviewLayer()
        if !CommandLine.arguments.contains("--probe-only") { capture.session = session }
        capture.videoGravity = .resizeAspect
        return capture
    }
    // A layer that is handed its pictures elsewhere (captureLayer's, or RTPVideoSource's).
    init(layer content: CALayer) {
        preview = content
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(preview)
        layer?.addSublayer(overlay)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) not implemented") }
    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        preview.frame = bounds
        overlay.frame = bounds
        CATransaction.commit()
    }
    // Another source's layer in place of the one shown, hidden until it has pictures.
    func show(_ content: CALayer) {
        guard content !== preview else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.isHidden = true
        content.frame = bounds
        layer?.replaceSublayer(preview, with: content)
        preview = content
        CATransaction.commit()
    }
    func setLive(_ live: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        preview.isHidden = !live
        CATransaction.commit()
    }
}
