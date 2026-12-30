import AppKit
import CoreMedia
@preconcurrency import ScreenCaptureKit

/// Floating windows that show a screen or another app's window live. What to show is picked in macOS's own
/// picker, which also is the permission.
@MainActor
final class PictureInPicture: NSObject, SCContentSharingPickerObserver {
    static let shared = PictureInPicture()
    private var windows: [PiPWindow] = []

    func pick() {
        let p = SCContentSharingPicker.shared
        var c = SCContentSharingPickerConfiguration()
        c.allowedPickerModes = [.singleDisplay, .singleWindow]
        p.defaultConfiguration = c
        p.add(self)
        p.isActive = true
        p.present()
    }

    private func donePicking() {
        SCContentSharingPicker.shared.remove(self)
        SCContentSharingPicker.shared.isActive = false
    }

    func show(_ filter: SCContentFilter) {
        let w = PiPWindow(filter)
        windows.append(w)
        w.onClose = { [weak self, weak w] in self?.windows.removeAll { $0 === w } }
        w.open()
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        Task { @MainActor in self.donePicking(); self.show(filter) }
    }
    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) { Task { @MainActor in self.donePicking() } }
    nonisolated func contentSharingPickerStartDidFailWithError(_ error: any Error) { Task { @MainActor in self.donePicking() } }
}

@MainActor
private final class PiPWindow: NSObject, NSWindowDelegate, SCStreamOutput, SCStreamDelegate {
    private let filter: SCContentFilter
    private let size: CGSize
    private var stream: SCStream?
    private var panel: NSPanel?
    private let picture = CALayer()
    private let frames = DispatchQueue(label: "app.prism.pip", qos: .userInteractive)
    var onClose: (() -> Void)?

    init(_ filter: SCContentFilter) {
        self.filter = filter
        size = CGSize(width: max(1, filter.contentRect.width), height: max(1, filter.contentRect.height))
    }

    func open() {
        let w = 480.0, h = (w * size.height / size.width).rounded()
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: w, height: h), styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel, .utilityWindow], backing: .buffered, defer: false)
        p.isReleasedWhenClosed = false
        p.title = String(localized: "Picture in Picture")
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        p.isMovableByWindowBackground = true
        p.level = .floating
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.contentAspectRatio = NSSize(width: w, height: h)
        p.contentMinSize = NSSize(width: 160, height: (160 * h / w).rounded())
        let v = NSView()
        v.wantsLayer = true
        v.layer?.backgroundColor = .black
        picture.contentsGravity = .resizeAspect
        picture.frame = CGRect(x: 0, y: 0, width: w, height: h)
        picture.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        v.layer?.addSublayer(picture)
        p.contentView = v
        p.setContentSize(NSSize(width: w, height: h))
        if let s = NSScreen.main?.visibleFrame { p.setFrameOrigin(NSPoint(x: s.maxX - w - 20, y: s.minY + 20)) }
        p.delegate = self
        panel = p
        p.orderFrontRegardless()
        start()
    }

    /// macOS only sends a frame when the picture changes, 30 a second at most.
    private func start() {
        guard stream == nil else { return }
        let c = SCStreamConfiguration()
        let k = min(Double(filter.pointPixelScale), 1920 / size.width)
        c.width = Int(size.width * k)
        c.height = Int(size.height * k)
        c.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        c.queueDepth = 3
        let s = SCStream(filter: filter, configuration: c, delegate: self)
        do { try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: frames) } catch { return }
        stream = s
        s.startCapture { [weak self] error in if error != nil { Task { @MainActor in self?.panel?.close() } } }
    }

    private func stop() {
        stream?.stopCapture()
        stream = nil
    }

    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard let image = buffer.imageBuffer, let surface = CVPixelBufferGetIOSurface(image)?.takeUnretainedValue() else { return }
        nonisolated(unsafe) let s = surface
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.picture.contents = s
                CATransaction.commit()
            }
        }
    }

    /// The window or screen it showed is gone.
    nonisolated func stream(_ stream: SCStream, didStopWithError error: any Error) {
        Task { @MainActor in if self.stream != nil { self.stream = nil; self.panel?.close() } }
    }

    /// Capturing for a window nobody can see is wasted work.
    func windowDidChangeOcclusionState(_ n: Notification) {
        if panel?.occlusionState.contains(.visible) == true { start() } else { stop() }
    }

    func windowWillClose(_ n: Notification) {
        stop()
        panel?.delegate = nil
        panel = nil
        onClose?()
    }
}
