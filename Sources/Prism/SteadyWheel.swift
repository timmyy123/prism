import AppKit

/// Lets the wheel switch weapons while Shift is held, in games streamed to a browser.
/// With Shift down macOS turns a wheel turn sideways. Xbox Cloud Gaming passes that on as a sideways turn, and a shooter
/// that sprints with Shift ignores it. So while a browser is in front, the scroll hook keeps the wheel going up and down.
/// This only tells that hook when. It adds no hook of its own, and nothing is held back or dropped.
@MainActor
final class SteadyWheel {
    private let hook: ScrollReverser
    private var observer: NSObjectProtocol?
    private var browsers: [String: Bool] = [:]

    init(_ hook: ScrollReverser) { self.hook = hook }

    func update(on: Bool) {
        if on, observer == nil {
            observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.appChanged() }
            }
            appChanged()
        } else if !on, let observer {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            self.observer = nil
            hook.staysUpright = false
        }
    }

    private func appChanged() {
        hook.staysUpright = isBrowser(NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
    }

    /// An app that opens web pages, or a page a browser runs as an app of its own (com.google.Chrome.app.…).
    private func isBrowser(_ id: String?) -> Bool {
        guard let id else { return false }
        if let known = browsers[id] { return known }
        let all = NSWorkspace.shared.urlsForApplications(toOpen: URL(string: "https://play.xbox.com")!).compactMap { Bundle(url: $0)?.bundleIdentifier }
        let answer = all.contains { id == $0 || id.hasPrefix($0 + ".app.") }
        browsers[id] = answer
        return answer
    }
}
