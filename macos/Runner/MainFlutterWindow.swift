import Cocoa
import FlutterMacOS
import OpenBeanKit

class MainFlutterWindow: NSWindow {
  private var microphone: VirtualMicrophone?
  private var lightweight: LightweightMic?
  private let lightPreference = "soundcoreLightMic"
  private var switching = false

  func switchToLightMic() {
    guard !switching, attachedSheet == nil, microphone?.canLaunchLightMic == true else { return }
    let prompt = NSAlert()
    prompt.messageText = "切换到轻量麦克风？"
    prompt.informativeText = "将关闭管理界面，重新连接录音豆。仅向 BlackHole 2ch 输出声音，不在 Mac 保存录音或转写。可从菜单栏返回完整版。"
    prompt.addButton(withTitle: "切换")
    prompt.addButton(withTitle: "取消")
    guard prompt.runModal() == .alertFirstButtonReturn,
          microphone?.canLaunchLightMic == true, LightweightMic.boundRecorder != nil else { return }
    switching = true
    // A cold process releases the Dart heap, graphics context and all plugins.
    // The new process waits for this one to exit before creating its BLE link.
    let defaults = UserDefaults.standard
    defaults.set(true, forKey: lightPreference)
    defaults.synchronize()
    let config = NSWorkspace.OpenConfiguration()
    config.createsNewApplicationInstance = true
    config.activates = false
    NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) {
      [weak self] app, error in
      DispatchQueue.main.async {
        guard let self else { return }
        self.switching = false
        guard let app, app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              self.microphone?.canLaunchLightMic == true else {
          defaults.removeObject(forKey: self.lightPreference)
          if let error { NSAlert(error: error).runModal() }
          return
        }
        NSApp.terminate(nil)
      }
    }
  }

  private func startLightMic(_ recorder: BoundRecorder) {
    NSApp.setActivationPolicy(.accessory)
    orderOut(nil)
    Task { @MainActor [weak self] in
      guard let self else { return }
      let identifier = Bundle.main.bundleIdentifier!
      for _ in 0..<100 {
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
        if !others.contains(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated }) {
          lightweight = LightweightMic(target: recorder) { [weak self] in
            guard let self else { return }
            self.lightweight = nil
            self.startManager()
          }
          return
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
      }
      // If a recording began during the handoff, keep the old process.
      NSApp.terminate(nil)
    }
  }

  override func performClose(_ sender: Any?) {
    hideToMenuBar()
  }

  func hideToMenuBar() {
    guard attachedSheet == nil else { return }
    orderOut(nil)
    // Keep the Dock as a fallback if the user has hidden the status item.
    if microphone?.menuAvailable == true {
      NSApp.setActivationPolicy(.accessory)
    }
  }

  func showManager() {
    if let lightweight { lightweight.returnToManager(); return }
    guard microphone != nil else { return }
    if NSApp.activationPolicy() != .regular {
      NSApp.setActivationPolicy(.regular)
    }
    if isMiniaturized { deminiaturize(nil) }
    NSApp.activate(ignoringOtherApps: true)
    makeKeyAndOrderFront(nil)
  }

  private var wakeObserver: NSObjectProtocol?
  private var wakeChannel: FlutterMethodChannel?

  override func awakeFromNib() {
    super.awakeFromNib()
    isReleasedWhenClosed = false
    standardWindowButton(.closeButton)?.toolTip = "收起到菜单栏，继续后台运行"
    if UserDefaults.standard.bool(forKey: lightPreference) || CommandLine.arguments.contains("--light-mic"),
       !NSEvent.modifierFlags.contains(.option), let recorder = LightweightMic.boundRecorder {
      startLightMic(recorder)
    } else {
      startManager()
    }
  }

  private func startManager() {
    UserDefaults.standard.removeObject(forKey: lightPreference)
    let flutterViewController = FlutterViewController()
    self.contentViewController = flutterViewController

    // Match the recorder's phone-like layout on first launch while keeping the
    // native macOS window fully resizable.
    self.contentMinSize = NSSize(width: 520, height: 720)
    self.setContentSize(NSSize(width: 625, height: 1000))
    self.center()

    RegisterGeneratedPlugins(registry: flutterViewController)

    let channel = FlutterMethodChannel(
      name: "com.anker.anker_recorder/system_wake",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    microphone = VirtualMicrophone(
      window: self, messenger: flutterViewController.engine.binaryMessenger
    )
    self.wakeChannel = channel
    self.wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didWakeNotification,
      object: nil,
      queue: .main
    ) { [weak channel] _ in
      channel?.invokeMethod("didWake", arguments: nil)
    }

    DispatchQueue.main.async { [weak self] in self?.showManager() }
  }

  deinit {
    if let observer = wakeObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(observer)
    }
  }
}
