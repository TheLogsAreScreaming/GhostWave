import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)
    // Below this the layout has no room (the app is laid out for phone
    // widths and up).
    self.contentMinSize = NSSize(width: 400, height: 600)
    // Reopens where and as large as the user last left it.
    self.setFrameAutosaveName("GhostWaveMainWindow")

    RegisterGeneratedPlugins(registry: flutterViewController)

    super.awakeFromNib()
  }
}
