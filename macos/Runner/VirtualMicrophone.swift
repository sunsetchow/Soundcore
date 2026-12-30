import Cocoa
import FlutterMacOS

/// The Dart recorder remains the sole owner of the Bluetooth connection.
/// All control and decode work is serialized on the platform thread. Only the
/// fixed-size ring buffer crosses into the HAL render callback.
final class VirtualMicrophone: NSObject {
  private weak var window: MainFlutterWindow?
  private let control: FlutterMethodChannel
  private let audio: FlutterBasicMessageChannel
  private let bridge = AudioBridge()
  private var decoder: MicrophoneDecoder?
  private var heartbeat: Timer?
  private var audioActivity: NSObjectProtocol?
  var menuAvailable: Bool { item.isVisible && item.button != nil }
  private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
  private let micToggle = NSMenuItem()
  private let cleanupToggle = NSMenuItem()
  private let cleanupNote = NSMenuItem()
  private let cleanupPreference = "beanMicAutoDelete"
  private var autoDelete = false
  private var temporary = false
  private let menu = NSMenu()
  private let label = NSMenuItem()
  private let record = NSMenuItem()
  private let lite = NSMenuItem()
  private var canSwitch = false
  var canLaunchLightMic: Bool { canSwitch && !busy && !recording && !paused && online }
  private var ready = false
  private var online = false
  private var recording = false
  private var paused = false
  private var busy = false
  private var lastFrame: TimeInterval?
  private var problem: String?
  private var lastStatus = ""
  private(set) var enabled = false
  private let preference = "beanMicEnabled"

  init(window: MainFlutterWindow, messenger: FlutterBinaryMessenger) {
    self.window = window
    let name = "com.anker.anker_recorder/mic"
    control = FlutterMethodChannel(name: name, binaryMessenger: messenger)
    audio = FlutterBasicMessageChannel(name: name + "/opus", binaryMessenger: messenger,
                                       codec: FlutterBinaryCodec.sharedInstance())
    super.init()
    menu.autoenablesItems = false
    label.isEnabled = false
    menu.addItem(label)
    menu.addItem(.separator())
    record.target = self
    record.action = #selector(toggleRecord)
    menu.addItem(record)
    menu.addItem(withTitle: "显示 Soundcore Manager", action: #selector(showWindow), keyEquivalent: "").target = self
    micToggle.target = self
    micToggle.action = #selector(toggleMicrophone)
    menu.addItem(micToggle)
    cleanupToggle.title = "结束后清理临时录音"
    cleanupToggle.target = self
    cleanupToggle.action = #selector(toggleCleanup)
    menu.addItem(cleanupToggle)
    cleanupNote.isEnabled = false
    cleanupNote.isHidden = true
    menu.addItem(cleanupNote)
    menu.addItem(.separator())
    lite.title = "切换到轻量麦克风…"
    lite.target = self
    lite.action = #selector(switchMode)
    menu.addItem(lite)
    menu.addItem(.separator())
    menu.addItem(withTitle: "退出 Soundcore Manager", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
      .target = NSApp

    // Show the recorder controls immediately, independently of Flutter, BLE,
    // the saved output preference and driver availability.
    item.menu = menu
    item.isVisible = true
    render(publish: false)

    control.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(nil); return }
      switch call.method {
      case "initialize":
        self.lastStatus = ""
        self.autoDelete = UserDefaults.standard.bool(forKey: self.cleanupPreference)
        self.configure(UserDefaults.standard.bool(forKey: self.preference))
      case "enable":
        let on = call.arguments as? Bool == true
        UserDefaults.standard.set(on, forKey: self.preference)
        self.configure(on)
      case "autoDelete":
        self.setCleanup(call.arguments as? Bool == true)
      case "cleanupNote":
        self.cleanupNote.title = call.arguments as? String ?? ""
        self.cleanupNote.isHidden = self.cleanupNote.title.isEmpty
      case "state":
        guard let state = call.arguments as? [String: Bool] else { result(nil); return }
        let wasActive = self.online && self.recording
        self.online = state["online"] == true
        self.recording = state["recording"] == true
        self.canSwitch = state["canSwitch"] == true
        self.ready = state["ready"] == true
        self.paused = state["paused"] == true
        self.temporary = state["temporary"] == true
        if wasActive != (self.online && self.recording) {
          self.resetStream()
          self.reconcile()
        }
        self.render()
      case "detach": self.configure(false)
      default: result(FlutterMethodNotImplemented); return
      }
      result(nil)
    }
    audio.setMessageHandler { [weak self] message, reply in
      if let packet = message as? Data, packet.count == 160 { self?.consume(packet) }
      reply(nil)
    }
  }

  private func configure(_ on: Bool) {
    enabled = on
    heartbeat?.invalidate()
    heartbeat = nil
    resetStream()
    reconcile()
  }

  // Only a running microphone needs the short driver recovery interval.
  private func scheduleHeartbeat() {
    guard enabled else { return }
    let interval: TimeInterval = online && recording ? 2 : 30
    guard heartbeat?.timeInterval != interval else { return }
    heartbeat?.invalidate()
    let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.reconcile() }
    timer.tolerance = interval / 10
    RunLoop.main.add(timer, forMode: .common)
    heartbeat = timer
  }

  private func endAudioActivity() {
    if let audioActivity { ProcessInfo.processInfo.endActivity(audioActivity) }
    audioActivity = nil
  }

  private func resetStream() {
    endAudioActivity()
    bridge.stop()
    decoder = nil
    lastFrame = nil
    problem = nil
  }

  private func reconcile() {
    defer { render() }
    guard enabled else { return }
    scheduleHeartbeat()
    guard online && recording else {
      problem = AudioBridge.findOutputDevice(named: bridge.targetName) == nil
        ? "未找到 BlackHole 2ch，请检查虚拟声卡。" : nil
      return
    }
    do {
      if decoder == nil { decoder = try MicrophoneDecoder() }
      try bridge.ensureRunning()
      if audioActivity == nil {
        audioActivity = ProcessInfo.processInfo.beginActivity(
          options: .userInitiatedAllowingIdleSystemSleep,
          reason: "Stream live Soundcore microphone audio to BlackHole"
        )
      }
      problem = nil
    } catch {
      resetStream()
      problem = error.localizedDescription
    }
  }

  private func consume(_ packet: Data) {
    guard enabled, online, recording, let decoder else { return }
    do {
      let pcm = try decoder.decode(packet)
      guard pcm.frameLength > 0 else { return }
      bridge.feed(pcm)
      let now = ProcessInfo.processInfo.systemUptime
      let resumed = !receiving
      lastFrame = now
      if resumed { render() }
    } catch {
      resetStream()
      problem = "音频解码失败，正在重试"
      render()
    }
  }

  private var receiving: Bool {
    guard let lastFrame else { return false }
    return ProcessInfo.processInfo.systemUptime - lastFrame < 2
  }

  private func render(publish: Bool = true) {
    let status: String
    if !enabled {
      let recorder = !online ? "未连接" : paused ? "已暂停" : recording ? "录音中" : "已连接"
      status = recorder + " · 外置麦克风已关闭"
    }
    else if let problem { status = problem }
    else if !online { status = "等待连接录音豆" }
    else if paused { status = "录音已暂停" }
    else if !recording { status = "已就绪，开始录音后收音" }
    else if !receiving { status = "录音中，等待实时音频" }
    else { status = "正在收音 · 48 kHz" }
    micToggle.title = enabled ? "关闭外置麦克风（不停止录音）" : "开启外置麦克风"
    cleanupToggle.state = autoDelete ? .on : .off
    let startTitle = enabled && autoDelete ? "开始临时收音" : "开始录音"
    record.title = recording ? (temporary ? "停止并清理临时录音" : "停止并保存录音")
                             : (paused ? "继续录音" : startTitle)
    record.isEnabled = ready && !busy
    lite.isEnabled = canLaunchLightMic
    guard status != lastStatus else { return }
    lastStatus = status
    label.title = status
    if let button = item.button {
      let symbol = receiving ? "mic.fill" : enabled ? "mic" : "mic.slash"
      let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Soundcore Manager")
      image?.isTemplate = true
      button.image = image
      button.title = image == nil ? "SC" : ""
      button.toolTip = "Soundcore Manager · " + status
      button.setAccessibilityLabel("Soundcore Manager")
    }
    guard publish else { return }
    control.invokeMethod("status", arguments: ["enabled": enabled, "status": status, "autoDelete": autoDelete, "receiving": receiving])
  }

  @objc private func toggleRecord() {
    guard ready, !busy else { return }
    busy = true
    render()
    control.invokeMethod("record", arguments: !recording) { [weak self] _ in
      self?.busy = false
      self?.render()
    }
  }

  @objc private func switchMode() {
    guard canLaunchLightMic else { return }
    window?.switchToLightMic()
  }

  @objc private func showWindow() {
    window?.showManager()
  }

  @objc private func toggleCleanup() { setCleanup(!autoDelete) }

  private func setCleanup(_ on: Bool) {
    autoDelete = on
    UserDefaults.standard.set(on, forKey: cleanupPreference)
    lastStatus = ""
    render()
  }

  @objc private func toggleMicrophone() {
    let on = !enabled
    UserDefaults.standard.set(on, forKey: preference)
    configure(on)
  }

  deinit {
    endAudioActivity()
    heartbeat?.invalidate()
    NSStatusBar.system.removeStatusItem(item)
  }
}
