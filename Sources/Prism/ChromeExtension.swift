import AppKit
import SwiftUI

/// Upscaling and frame generation for Xbox Cloud Gaming, a Chrome extension that runs without Prism. Prism doesn't
/// contain it: the button gets the current one from GitHub. Chrome takes extensions from outside its store only by
/// hand, so Prism opens Chrome's page for them and, on top of it, a small window with the steps and the folder to drag there.
@MainActor
@Observable
final class ChromeExtension {
    static let shared = ChromeExtension()
    static var chrome: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome") }

    private nonisolated static let link = URL(string: "https://github.com/timmyy123/prism/raw/main/ChromeExtension.zip")!
    /// Chrome keeps running the extension from this folder.
    private static let folder = URL.applicationSupportDirectory.appending(path: "Prism/Prism Chrome Extension", directoryHint: .isDirectory)

    private(set) var isBusy = false
    private(set) var failed = false

    func install() {
        guard !isBusy, let chrome = Self.chrome else { return }
        isBusy = true
        failed = false
        Task {
            defer { isBusy = false }
            do { try await Self.download() } catch { failed = true; return }
            NSWorkspace.shared.open([URL(string: "chrome://extensions")!], withApplicationAt: chrome, configuration: NSWorkspace.OpenConfiguration()) { app, _ in
                guard let pid = app?.processIdentifier else { return }
                // Chrome's window may still be coming from another Space.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { Self.showSteps(over: pid) }
            }
        }
    }

    /// Puts the current extension in its folder. The one from before stays unless the new one arrived whole.
    private nonisolated static func download() async throws {
        let request = URLRequest(url: link, cachePolicy: .reloadIgnoringLocalCacheData)
        let (zip, response) = try await URLSession.shared.download(for: request)
        let files = FileManager.default
        defer { try? files.removeItem(at: zip) }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        let home = await folder
        try files.createDirectory(at: home.deletingLastPathComponent(), withIntermediateDirectories: true)
        let work = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: home, create: true)
        defer { try? files.removeItem(at: work) }
        let unzip = Process()
        unzip.executableURL = URL(filePath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", zip.path, work.path]
        try unzip.run()
        unzip.waitUntilExit()
        let new = work.appending(path: "ChromeExtension", directoryHint: .isDirectory)
        guard unzip.terminationStatus == 0, files.fileExists(atPath: new.appending(path: "manifest.json").path) else { throw URLError(.cannotDecodeContentData) }
        try? files.removeItem(at: home)
        try files.moveItem(at: new, to: home)
    }

    private static var steps: NSPanel?

    private static func showSteps(over pid: pid_t) {
        steps?.close()
        let view = NSHostingView(rootView: Steps(folder: folder) { steps?.close(); steps = nil })
        let panel = NSPanel(contentRect: CGRect(origin: .zero, size: view.fittingSize), styleMask: [.titled, .closable, .nonactivatingPanel, .fullSizeContentView],
                            backing: .buffered, defer: false)
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = view
        // In the lower half of Chrome's window: the switch is at its top, and there is room above to drop the folder.
        let primary = NSScreen.screens.first?.frame.height ?? 0
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        let bounds = windows.first { $0[kCGWindowOwnerPID as String] as? pid_t == pid && $0[kCGWindowLayer as String] as? Int == 0
            && (($0[kCGWindowBounds as String] as? [String: Double])?["Height"] ?? 0) > 200 }?[kCGWindowBounds as String]
        if let bounds, let r = CGRect(dictionaryRepresentation: bounds as! CFDictionary) {
            panel.setFrameOrigin(CGPoint(x: r.midX - panel.frame.width / 2, y: primary - r.maxY + 60))
        } else {
            panel.center()
        }
        panel.orderFrontRegardless()
        steps = panel
    }
}

private struct Steps: View {
    let folder: URL
    let done: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add the Extension to Chrome").font(.headline)
            Label { Text("Turn on Developer mode at the top right of this page.") } icon: { Image(systemName: "1.circle.fill") }
            Label { Text("Drag this folder onto the page.") } icon: { Image(systemName: "2.circle.fill") }
            FolderToDrag(url: folder, dropped: done).frame(width: 96, height: 96).frame(maxWidth: .infinity)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 300)
        .padding(EdgeInsets(top: 34, leading: 20, bottom: 16, trailing: 20))
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
        .ignoresSafeArea()
    }
}

/// The folder's icon, to drag just as from Finder.
private struct FolderToDrag: NSViewRepresentable {
    let url: URL
    let dropped: () -> Void

    func makeNSView(context: Context) -> Icon { Icon(url, dropped) }
    func updateNSView(_ view: Icon, context: Context) {}

    final class Icon: NSImageView, NSDraggingSource {
        private let url: URL
        private let dropped: () -> Void

        init(_ url: URL, _ dropped: @escaping () -> Void) {
            self.url = url
            self.dropped = dropped
            super.init(frame: .zero)
            image = NSWorkspace.shared.icon(forFile: url.path)
            imageScaling = .scaleProportionallyUpOrDown
            setAccessibilityLabel(url.lastPathComponent)
        }
        required init?(coder: NSCoder) { nil }

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
        override func mouseDown(with event: NSEvent) {}
        override func mouseDragged(with event: NSEvent) {
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            item.setDraggingFrame(bounds, contents: image)
            beginDraggingSession(with: [item], event: event, source: self)
        }
        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { [.copy, .link, .generic] }
        func draggingSession(_ session: NSDraggingSession, endedAt point: NSPoint, operation: NSDragOperation) {
            if !operation.isEmpty { dropped() }
        }
    }
}
