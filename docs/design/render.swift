// Renders one design artboard to a PNG at twice its declared size.
//
// The artboards are plain HTML with inline styles, so WebKit resolves them
// with the same system font stack the app uses. `render.sh` drives this for
// every artboard listed in canvas.json.

import AppKit
import WebKit

private let usage = "usage: render <artboard.dc.html> <width> <height> <out.png>\n"

@MainActor
private final class Snapshot: NSObject, WKNavigationDelegate {
    private let output: URL
    private let size: NSSize
    private var web: WKWebView!
    private(set) var finished = false
    private(set) var failure: String?

    init(output: URL, size: NSSize) {
        self.output = output
        self.size = size
    }

    func load(_ page: URL) {
        web = WKWebView(frame: NSRect(origin: .zero, size: size))
        web.navigationDelegate = self
        // An off-screen window gives the view a real backing store without
        // putting anything on the user's screen.
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = web
        window.setFrameOrigin(NSPoint(x: -30_000, y: -30_000))
        window.orderFront(nil)
        web.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
    }

    func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) {
        // Give layout and font loading a moment before capturing.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self.capture() }
    }

    func webView(
        _ view: WKWebView, didFail navigation: WKNavigation!, withError error: Error
    ) {
        failure = error.localizedDescription
        finished = true
    }

    private func capture() {
        let configuration = WKSnapshotConfiguration()
        configuration.rect = NSRect(origin: .zero, size: size)
        // snapshotWidth is in points and the display's backing scale is applied
        // on top, so divide it out to land on exactly 2x wherever this runs.
        let backing = NSScreen.main?.backingScaleFactor ?? 1
        configuration.snapshotWidth =
            NSNumber(value: Double(size.width) * 2 / Double(backing))
        web.takeSnapshot(with: configuration) { image, error in
            defer { self.finished = true }
            guard let image,
                  let tiff = image.tiffRepresentation,
                  let bitmap = NSBitmapImageRep(data: tiff),
                  let png = bitmap.representation(using: .png, properties: [:])
            else {
                self.failure = error?.localizedDescription ?? "no image"
                return
            }
            do {
                try png.write(to: self.output)
                print("\(self.output.lastPathComponent) \(bitmap.pixelsWide)x\(bitmap.pixelsHigh)")
            } catch {
                self.failure = error.localizedDescription
            }
        }
    }
}

@MainActor
private func main() -> Int32 {
    let arguments = CommandLine.arguments
    guard arguments.count == 5,
          let width = Double(arguments[2]), let height = Double(arguments[3])
    else {
        FileHandle.standardError.write(Data(usage.utf8))
        return 2
    }
    NSApplication.shared.setActivationPolicy(.accessory)
    let snapshot = Snapshot(
        output: URL(fileURLWithPath: arguments[4]),
        size: NSSize(width: width, height: height))
    snapshot.load(URL(fileURLWithPath: arguments[1]))

    let deadline = Date().addingTimeInterval(30)
    while !snapshot.finished, Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }
    if let failure = snapshot.failure {
        FileHandle.standardError.write(Data("render failed: \(failure)\n".utf8))
        return 1
    }
    guard snapshot.finished else {
        FileHandle.standardError.write(Data("render timed out\n".utf8))
        return 1
    }
    return 0
}

exit(MainActor.assumeIsolated { main() })
