// SPDX-License-Identifier: Apache-2.0
// Adapted from BeanMic f36a6fa. Standalone menu, shared Manager preferences,
// bound peripheral only, no Flutter engine, file export or transcription.
import Cocoa
import CoreBluetooth
import OpenBeanKit

/// Accessed on the Link's serial queue. Only a timestamp crosses to the UI.
private final class MicDecoder {
  private var decoder: MicrophoneDecoder?
  private(set) var lastSample: TimeInterval?
  private let bridge: AudioBridge
  private let log: MicEventLog
  private var reportedDecodeError = false

  init(_ bridge: AudioBridge, log: MicEventLog) {
    self.bridge = bridge
    self.log = log
  }

  func feed(_ packet: [UInt8]) {
    do {
      if decoder == nil { decoder = try MicrophoneDecoder() }
      guard let pcm = try decoder?.decode(Data(packet)), pcm.frameLength > 0 else { return }
      bridge.feed(pcm)
      if lastSample == nil { log.write("首帧音频已解码，送入 BlackHole 2ch 输出缓冲区") }
      lastSample = ProcessInfo.processInfo.systemUptime
    } catch {
      decoder = nil
      if !reportedDecodeError {
        reportedDecodeError = true
        log.write("音频帧解码失败，将重建解码器")
      }
    }
  }
}

@MainActor
final class LightweightMic: NSObject {
  private let target: BoundRecorder
  private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
  private var link: OpenBeanKit.Link?
  private var manualSearch = false
  private let bridge = AudioBridge()
  private var session: D3200Session?
  private var stream: RealtimeStream?
  private var decoder: MicDecoder?
  private var connectTask: Task<Void, Never>?
  private var monitor: Task<Void, Never>?
  private var activity: NSObjectProtocol?
  private var liveID: UInt32?
  private var knownIDs = Set<UInt32>()
  private var cleanupID: UInt32?
  private var started: TimeInterval = 0
  private var busy = false
  private var generation = 0
  private let log = MicEventLog(directory: FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("Logs/Soundcore Manager", isDirectory: true))
  private var note = "正在连接已绑定的录音豆…" {
    didSet { if note != oldValue { log.write(note) } }
  }
  private var battery: Int?
  private var cleanup: Bool { UserDefaults.standard.bool(forKey: "beanMicAutoDelete") }
  private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
  private let restore: () -> Void

  static var dataFolder: URL {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("AnkerRecorder")
  }

  static var boundRecorder: BoundRecorder? {
    guard let data = try? Data(contentsOf: dataFolder.appendingPathComponent("bound_device.json")),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          root["bound"] as? Bool == true, let device = root["device"] as? [String: Any],
          let value = device["id"] as? String, let id = UUID(uuidString: value) else { return nil }
    return BoundRecorder(id: id, address: device["macAddress"] as? String)
  }

  init(target: BoundRecorder, restore: @escaping () -> Void) {
    self.target = target
    self.restore = restore
    super.init()
    log.write("轻量麦克风启动")
    reconnect()
  }

  private func render() {
    let live = liveID != nil
    let text = live ? "mic.fill" : session == nil ? "mic.slash" : "mic"
    item.button?.image = NSImage(systemSymbolName: text, accessibilityDescription: "轻量麦克风")
    item.button?.setAccessibilityLabel("轻量麦克风 · " + note)
    item.button?.contentTintColor = live ? .systemRed : nil
    item.button?.toolTip = "轻量麦克风 · " + note
    let menu = NSMenu()
    menu.autoenablesItems = false
    func add(_ title: String, _ selector: Selector? = nil, enabled: Bool = true) -> NSMenuItem {
      let entry = menu.addItem(withTitle: title, action: selector, keyEquivalent: "")
      entry.target = self
      entry.isEnabled = selector != nil && enabled
      return entry
    }
    _ = add("轻量麦克风 · BlackHole 2ch" + (battery.map { " · \($0)%" } ?? ""))
    _ = add(note)
    menu.addItem(.separator())
    _ = add(live ? "停止收音" : "开始收音", #selector(toggle), enabled: !busy && session != nil)
    add("结束后清理临时录音", #selector(changeCleanup), enabled: !busy).state = cleanup ? .on : .off
    _ = add("仅收音，不在 Mac 保存或转写")
    _ = add("仅清理收音期间新建的临时录音")
    menu.addItem(.separator())
    let retry = add("搜索并重新连接", #selector(reconnectNow), enabled: !busy && !manualSearch)
    retry.keyEquivalent = "r"
    retry.toolTip = "立即查找已绑定的录音豆，跳过自动重连等待"
    add("查看日志", #selector(openLog)).keyEquivalent = "l"
    _ = add("返回完整版 · 录音与转写", #selector(returnToManager), enabled: !busy && !live)
    _ = add("退出 Soundcore Manager", #selector(quit))
    item.menu = menu
  }

  @objc private func openLog() {
    log.flush()
    if !FileManager.default.fileExists(atPath: log.url.path) {
      log.write("轻量麦克风日志")
      log.flush()
    }
    if !FileManager.default.fileExists(atPath: log.url.path) {
      let alert = NSAlert()
      alert.messageText = "无法创建日志文件"
      alert.informativeText = "请检查磁盘可用空间和应用的写入权限。"
      alert.runModal()
    } else if !NSWorkspace.shared.open(log.url) {
      NSWorkspace.shared.activateFileViewerSelecting([log.url])
    }
  }

  @objc private func changeCleanup() {
    if cleanup { cleanupID = nil }
    UserDefaults.standard.set(!cleanup, forKey: "beanMicAutoDelete")
    log.write(cleanup ? "开启临时录音清理" : "关闭临时录音清理")
    render()
  }

  @objc private func quit() {
    log.write("退出轻量麦克风")
    log.flush()
    NSApp.terminate(nil)
  }

  @objc func returnToManager() {
    guard !busy && liveID == nil else { return }
    stop()
    restore()
  }

  @objc private func reconnectNow() {
    guard !stopped, !busy, !manualSearch else { return }
    if let id = liveID {
      let serial = take
      let prompt = NSAlert()
      prompt.messageText = "收音中，重新连接录音豆？"
      prompt.informativeText = "麦克风输出会短暂中断。录音豆将继续录音，本次录音不会自动清理。"
      prompt.addButton(withTitle: "重新连接")
      prompt.addButton(withTitle: "取消")
      guard prompt.runModal() == .alertFirstButtonReturn, liveID == id,
            serial == take, !busy, !stopped else { return }
    }
    log.write("用户请求搜索并重新连接")
    reconnect(manual: true)
  }

  private func tearDownLink() {
    generation += 1
    connectTask?.cancel()
    connectTask = nil
    if let link {
      link.sync { link.onDisconnect = nil; link.onEvent = nil }
      link.dropConnection()
    }
    endAudio()
    session = nil
    link = nil
    battery = nil
  }

  func stop() {
    log.write("返回完整版")
    log.flush()
    stopped = true
    tearDownLink()
    NSStatusBar.system.removeStatusItem(item)
  }

  // Like BeanMic, try an existing system connection, a cached peripheral
  // and an active scan. Manual retries skip the cached-only attempt.
  private func findRecorder(on link: OpenBeanKit.Link, scanFirst: Bool) async throws -> CBPeripheral {
    if let connected = link.retrieveConnected().first(where: { $0.identifier == target.id }) {
      return connected
    }
    if !scanFirst, let cached = link.retrieve(target.id) { return cached }
    note = "正在搜索已绑定的录音豆…"
    render()
    let found = await link.scan(seconds: 6, all: true)
    try Task.checkCancellation()
    let matches = found.filter {
      target.matches(id: $0.peripheral.identifier, address: $0.mac, serviceMatch: $0.serviceMatch)
    }
    if let exact = matches.first(where: { $0.peripheral.identifier == target.id }) {
      return exact.peripheral
    }
    if let sameRecorder = matches.first { return sameRecorder.peripheral }
    // A recorder may stop advertising while macOS is connecting to it.
    if let connected = link.retrieveConnected().first(where: { $0.identifier == target.id }) {
      return connected
    }
    throw LinkError.missing("已绑定的录音豆，请将它取出充电盒")
  }

  private var stopped = false
  private func reconnect(manual: Bool = false) {
    guard !stopped else { return }
    tearDownLink()
    let token = generation
    manualSearch = manual
    busy = false
    stopping = false
    armed = false
    inventoryKnown = false
    knownIDs.removeAll()
    note = manual ? "正在搜索已绑定的录音豆…" : "正在连接已绑定的录音豆…"
    render()
    connectTask = Task { [weak self] in
      guard let self else { return }
      var delay: UInt64 = 2
      var scanFirst = manual
      while token == generation && !Task.isCancelled {
        // A separate central per attempt isolates old timeouts and late
        // disconnect callbacks from a replacement connection.
        let link = OpenBeanKit.Link()
        self.link = link
        link.sync {
          link.logHandler = { _ in }
          link.onDisconnect = { [weak self, weak link] in
            Task { @MainActor in
              guard let self, let link, self.generation == token, self.link === link,
                    self.session != nil else { return }
              self.log.write("蓝牙链路已断开，自动重连")
              self.reconnect()
            }
          }
        }
        do {
          log.write(scanFirst ? "尝试连接，优先主动扫描" : "尝试连接，优先系统缓存")
          try await link.waitPoweredOn()
          try Task.checkCancellation()
          let device = try await findRecorder(on: link, scanFirst: scanFirst)
          try Task.checkCancellation()
          note = "正在连接录音豆…"
          render()
          try await link.connect(device, timeout: scanFirst ? 15 : 6, scanAssist: true)
          try Task.checkCancellation()
          log.write("蓝牙已连接，正在初始化录音豆")
          _ = await link.waitForWriteLimit(timeout: 2)
          try Task.checkCancellation()
          let s = D3200Session(link: link)
          try await s.handshake()
          try Task.checkCancellation()
          if s.authResult == nil {
            let auth = Self.dataFolder.appendingPathComponent("device_auth.json")
            _ = await s.authenticateIfConfigured(loadStatus: BindingCredentials.loadFirst(from: [auth]))
          }
          try Task.checkCancellation()
          let inventory = try? await s.listFiles()
          try Task.checkCancellation()
          guard let info = try await s.deviceInfo() else { throw LinkError.disconnected }
          guard token == generation, !Task.isCancelled else { return }
          knownIDs = Set((inventory ?? []).map(\.id))
          inventoryKnown = inventory != nil
          armed = inventoryKnown && info.recordingStatus == 0
          let activeID = info.recording == true ? inventory?.first?.id : nil
          if info.recording == true && activeID == nil { throw LinkError.missing("当前录音编号") }
          guard link.sync({ link.isConnected }) else { throw LinkError.disconnected }
          session = s
          manualSearch = false
          battery = info.micBattery
          link.sync {
            link.onEvent = { [weak self] packet in
              guard let event = DeviceEvent(packet: packet) else { return }
              let paused = packet.type == 0x18 && packet.id == 0x82 && packet.payload.first == 2
              Task { @MainActor in
                guard let self, self.generation == token else { return }
                self.event(event, paused: paused)
              }
            }
          }
          if let id = activeID {
            log.write("连接时设备正在录音，接入已有录音")
            begin(id, fresh: false)
          } else {
            note = "已连接 · 等待收音"
          }
          render()
          return
        } catch {
          guard token == generation && !Task.isCancelled else { return }
          link.sync { link.onDisconnect = nil; link.onEvent = nil }
          link.dropConnection()
          self.link = nil
          manualSearch = false
          scanFirst.toggle()
          log.write("连接失败 · \(failureType(error))")
          let reason: String
          switch error {
          case LinkError.bluetooth(let message): reason = message
          case LinkError.missing(let message) where message.hasPrefix("已绑定"): reason = "未找到录音豆，请将它取出充电盒"
          default: reason = "连接失败"
          }
          note = "\(reason) · \(delay) 秒后重试"
          render()
          try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
          delay = min(delay * 2, 15)
        }
      }
    }
  }

  // Never log raw packets, credentials, peripheral IDs or error descriptions.
  private func failureType(_ error: Error) -> String {
    switch error {
    case LinkError.timeout: return "等待设备响应超时"
    case LinkError.disconnected: return "蓝牙连接断开"
    case LinkError.bluetooth: return "蓝牙不可用"
    case LinkError.missing: return "未找到设备或缺少必要信息"
    default: return "错误码 \((error as NSError).code)"
    }
  }

  private func event(_ event: DeviceEvent, paused: Bool) {
    guard let s = session else { return }
    switch event {
    case .recordingStarted(let id):
      log.write("收到设备的新录音通知")
      if liveID != id { begin(id, fresh: true) }
    case .recordingStopped:
      // The two replies to our own pause + stop are handled by toggle().
      guard !stopping else { return }
      guard let id = liveID else {
        if busy {
          take += 1
          busy = false
          armed = false
          note = "启动期间设备已停止或暂停 · 保留设备录音"
          render()
        }
        return
      }
      if paused {
        endAudio()
        note = "已暂停 · 保留设备录音"
        render()
      } else {
        finish(id, on: s)
      }
    case .battery(let level, _):
      battery = level
      render()
    default: break
    }
  }

  private var stopping = false
  private var take = 0
  private var armed = false
  private var inventoryKnown = false

  @objc private func toggle() {
    guard let s = session, !busy else { return }
    let serial = take
    let current = liveID
    busy = true
    stopping = current != nil
    note = stopping ? "正在停止收音…" : "正在启动收音…"
    render()
    Task {
      do {
        if let id = current {
          try await s.pauseRecording()
          guard session === s, liveID == id else { return }
          let closed = try await s.stopRecording(fileDoneTimeout: 2.5)
          guard session === s, liveID == id else { return }
          if closed != id {
            log.write("未能核对结束回执，取消清理")
            cleanupID = nil
          }
          finish(id, on: s)
        } else {
          try await startFromMenu(on: s, serial: serial)
        }
      } catch {
        guard session === s, take == serial else { return }
        log.write("收音操作失败 · \(failureType(error))")
        if stopping || !s.link.sync({ s.link.isConnected }) {
          reconnect()
        } else {
          startUnconfirmed()
        }
      }
    }
  }

  private func startUnconfirmed() {
    armed = false
    busy = false
    note = "未确认当前录音 · 请检查录音豆或重试收音"
    render()
  }

  private func startFromMenu(on s: D3200Session, serial: Int) async throws {
    func pending() -> Bool {
      session === s && take == serial && liveID == nil && busy && !stopping
    }
    let inventory = try? await s.listFiles()
    guard pending() else { return }
    let info = try await s.deviceInfo()
    guard pending() else { return }
    guard let recording = info?.recording else { startUnconfirmed(); return }
    knownIDs = Set((inventory ?? []).map(\.id))
    inventoryKnown = inventory != nil
    armed = inventoryKnown && info?.recordingStatus == 0
    // A paused or already active take can legitimately use an existing ID.
    let previous = info?.recordingStatus == 0 ? knownIDs : []
    if !recording {
      log.write("请求设备开始录音")
      do {
        try await s.startRecording()
        guard pending() else { return }
        log.write("设备已回复，等待新录音通知")
        try await Task.sleep(nanoseconds: 600_000_000)
      } catch LinkError.timeout(_) {
        guard pending() else { return }
        log.write("启动回执超时，查询设备状态")
      }
      guard pending() else { return }
      log.write("未收到新录音通知，保留蓝牙连接并查询录音列表")
    } else {
      log.write("设备已经在录音，直接查询当前录音")
    }
    // A list lookup alone never authorizes automatic deletion.
    armed = false
    note = "正在确认设备上的录音…"
    render()
    let id = try await MicStartRecovery.resolve(
      excluding: previous, pending: pending,
      isRecording: { try await s.deviceInfo()?.recording },
      newest: { try await s.listFiles().first?.id })
    guard pending() else { return }
    guard let id else { startUnconfirmed(); return }
    log.write("已通过列表确认录音，沿用当前连接接入实时音频")
    begin(id, fresh: false)
  }

  private func begin(_ id: UInt32, fresh: Bool) {
    guard let s = session else { return }
    let eligible = cleanup && armed && fresh && !knownIDs.contains(id) && liveID == nil
    knownIDs.insert(id)
    armed = false
    busy = false
    stopping = false
    endAudio()
    take += 1
    let serial = take
    started = now
    liveID = id
    cleanupID = eligible ? id : nil
    let dec = MicDecoder(bridge, log: log)
    decoder = dec
    do {
      try bridge.ensureRunning()
      stream = try s.startRealtime(fileId: id, discardFrames: true,
        onRefused: { [weak self] code in
          Task { @MainActor in
            guard let self, self.liveID == id, self.take == serial else { return }
            self.log.write("设备拒绝实时音频，返回码 \(code)，重新连接")
            self.reconnect()
          }
        }, onFrame: { _, frame in dec.feed(frame) })
      activity = ProcessInfo.processInfo.beginActivity(
        options: .userInitiatedAllowingIdleSystemSleep, reason: "Soundcore microphone")
      note = "正在等待实时音频"
    } catch {
      cleanupID = nil
      log.write("启动音频输出失败 · \(failureType(error))")
      note = "无法输出音频 · 请检查 BlackHole 2ch"
    }
    render()
    monitor = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        guard !Task.isCancelled, let self, self.take == serial else { return }
        if self.stopping { continue }
        do { try self.bridge.ensureRunning() } catch {
          self.cleanupID = nil
          self.note = "等待 BlackHole 2ch 恢复"
          self.render()
          continue
        }
        let sample = s.link.sync { dec.lastSample }
        if self.stream == nil || self.now - (sample ?? self.started) > 6 {
          self.log.write(self.stream == nil ? "实时流未建立，重新连接" : "超过 6 秒未解码到音频，重新连接")
          self.reconnect()
          return
        }
        if let sample, self.now - sample < 2 {
          let status = self.cleanupID == nil ? "正在收音 · 设备保留录音" : "正在临时收音"
          if self.note != status { self.note = status; self.render() }
        }
      }
    }
  }

  private func endAudio() {
    monitor?.cancel()
    monitor = nil
    stream?.stop()
    stream = nil
    decoder = nil
    liveID = nil
    cleanupID = nil
    bridge.stop()
    if let activity { ProcessInfo.processInfo.endActivity(activity) }
    activity = nil
  }

  private func finish(_ id: UInt32, on s: D3200Session) {
    let serial = take
    let elapsed = now - started
    let canClean = cleanupID == id && cleanup && bridge.isRunning &&
      s.link.sync { decoder?.lastSample != nil }
    stopping = true
    busy = true
    note = "正在结束收音…"
    render()
    Task {
      // Let BlackHole play the last buffered syllable before stopping HAL.
      try? await Task.sleep(nanoseconds: 380_000_000)
      guard session === s, take == serial, liveID == id else { return }
      let verified = canClean && bridge.isRunning && bridge.consumePulledCount() > 0
      endAudio()
      // Ignore duplicate stop notifications until cleanup has finished.
      stopping = verified
      armed = inventoryKnown
      busy = verified
      note = verified ? "正在核对临时录音…" : "收音结束 · 设备保留录音"
      render()
      guard verified else { return }
      defer {
        if session === s && take == serial {
          stopping = false
          busy = false
          render()
        }
      }
      do {
        try await Task.sleep(nanoseconds: 1_200_000_000)
        guard session === s, take == serial, cleanup else { return }
        let remaining = try await s.deleteFile(id: id) { file in
          guard self.session === s, self.take == serial, self.liveID == nil,
                self.cleanup, file.durationSeconds > 0,
                Double(file.durationSeconds) <= elapsed + 8 else { throw CancellationError() }
        }
        if session === s && take == serial {
          knownIDs = Set(remaining.map(\.id))
          note = "临时录音已清理"
        }
      } catch {
        if session === s && take == serial {
          log.write("清理未完成 · \(failureType(error))")
          note = "未确认清理结果 · 请检查设备"
        }
      }
    }
  }
}
