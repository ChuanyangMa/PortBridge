import AppKit

@main
enum PortBridgeApp {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.setActivationPolicy(.regular)
        if let url = Bundle.main.url(forResource: "PortBridge", withExtension: "icns"),
           let icon = NSImage(contentsOf: url) {
            // A custom Dock tile needs the optical padding normally supplied by macOS.
            app.applicationIconImage = NSImage(size: NSSize(width: 512, height: 512), flipped: false) { bounds in
                let frame = bounds.insetBy(dx: bounds.width * 0.05, dy: bounds.height * 0.05)
                icon.draw(in: frame, from: .zero, operation: .sourceOver, fraction: 1)
                return true
            }
        }
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
