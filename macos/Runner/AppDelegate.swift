import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate, NSWindowDelegate {
  // FlutterAppDelegate.mainFlutterWindow is weak. Keep the same engine and
  // plugin registrations alive while AppKit has no visible windows.
  @IBOutlet var residentWindow: MainFlutterWindow!

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    guard sender === residentWindow else { return true }
    residentWindow.hideToMenuBar()
    return false
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return false
  }

  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !flag || residentWindow.isMiniaturized {
      residentWindow.showManager()
      return false
    }
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
