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
  init(_ bridge: AudioBridge) { self.bridge = bridge }

  func feed(_ packet: [UInt8]) {
    do {
      if decoder == nil { decoder = try MicrophoneDecoder() }
      guard let pcm = try decoder?.decode(Data(packet)), pcm.frameLength > 0 else { return }
      bridge.feed(pcm)
      lastSample = ProcessInfo.processInfo.systemUptime
    } catch { decoder = nil }
  }
}

@MainActor
final class LightweightMic: NSObject {
  private let target: UUID
  private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
  private let link = OpenBeanKit.Link()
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
  private var note = "正在连接已绑定的录音豆…"
  private var battery: Int?
  private var cleanup: Bool { UserDefaults.standard.bool(forKey: "beanMicAutoDelete") }
  private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
  private let restore: () -> Void

  static var dataFolder: URL {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("AnkerRecorder")
  }

  static var boundID: UUID? {
    guard let data = try? Data(contentsOf: dataFolder.appendingPathComponent("bound_device.json")),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          root["bound"] as? Bool == true, let device = root["device"] as? [String: Any],
          let id = device["id"] as? String else { return nil }
    return UUID(uuidString: id)
  }

  init(target: UUID, restore: @escaping () -> Void) {
    self.target = target
    self.restore = restore
    super.init()
    link.sync {
      link.logHandler = { _ in }
      link.onDisconnect = { [weak self] in
        Task { @MainActor in self?.reconnect() }
      }
    }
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
    _ = add("返回完整版 · 录音与转写", #selector(returnToManager), enabled: !busy && !live)
    _ = add("退出 Soundcore Manager", #selector(quit))
    item.menu = menu
  }

  @objc private func changeCleanup() {
    if cleanup { cleanupID = nil }
    UserDefaults.standard.set(!cleanup, forKey: "beanMicAutoDelete")
    render()
  }

  @objc private func quit() { NSApp.terminate(nil) }

  @objc func returnToManager() {
    guard !busy && liveID == nil else { return }
    stop()
    restore()
  }

  func stop() {
    generation += 1
    connectTask?.cancel()
    stopped = true
    link.sync { link.onDisconnect = nil; link.onEvent = nil }
    endAudio()
    session = nil
    link.disconnect()
    NSStatusBar.system.removeStatusItem(item)
  }

  private var stopped = false
  private func reconnect() {
    guard !stopped else { return }
    generation += 1
    let token = generation
    connectTask?.cancel()
    endAudio()
    session = nil
    busy = false
    stopping = false
    armed = false
    knownIDs.removeAll()
    link.sync { link.onEvent = nil }
    link.dropConnection()
    note = "正在连接已绑定的录音豆…"
    render()
    connectTask = Task { [weak self] in
      guard let self else { return }
      var delay: UInt64 = 2
      while token == generation && !Task.isCancelled {
        do {
          try await link.waitPoweredOn()
          try Task.checkCancellation()
          guard let device = link.retrieve(target) else { throw LinkError.disconnected }
          try await link.connect(device, timeout: 10, scanAssist: true)
          try Task.checkCancellation()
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
          session = s
          battery = info.micBattery
          link.sync {
            self.link.onEvent = { [weak self] packet in
              guard let event = DeviceEvent(packet: packet) else { return }
              let paused = packet.type == 0x18 && packet.id == 0x82 && packet.payload.first == 2
              Task { @MainActor in
                guard let self, self.generation == token else { return }
                self.event(event, paused: paused)
              }
            }
          }
          note = "已连接 · 等待收音"
          if let id = activeID {
            begin(id, fresh: false)
          }
          render()
          return
        } catch {
          guard token == generation && !Task.isCancelled else { return }
          link.dropConnection()
          note = "等待录音豆 · 自动重连中"
          render()
          try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
          delay = min(delay * 2, 15)
        }
      }
    }
  }

  private func event(_ event: DeviceEvent, paused: Bool) {
    guard let s = session else { return }
    switch event {
    case .recordingStarted(let id):
      if liveID != id { begin(id, fresh: true) }
    case .recordingStopped:
      // The two replies to our own pause + stop are handled by toggle().
      guard !stopping, let id = liveID else { return }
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
    render()
    Task {
      do {
        if let id = current {
          try await s.pauseRecording()
          guard session === s, liveID == id else { return }
          let closed = try await s.stopRecording(fileDoneTimeout: 2.5)
          guard session === s, liveID == id else { return }
          if closed != id { cleanupID = nil }
          finish(id, on: s)
        } else {
          // Refresh the pre-start inventory for menu-initiated recordings.
          let inventory = try? await s.listFiles()
          guard session === s, serial == take, liveID == nil else { return }
          let info = try await s.deviceInfo()
          guard session === s, serial == take, liveID == nil else { return }
          guard info?.recording == false else { reconnect(); return }
          knownIDs = Set((inventory ?? []).map(\.id))
          inventoryKnown = inventory != nil
          armed = inventoryKnown && info?.recordingStatus == 0
          try await s.startRecording()
          try await Task.sleep(nanoseconds: 900_000_000)
          guard session === s, serial == take, busy, !stopping else { return }
          armed = false
          reconnect()  // No new-file event. Recheck recording state without arming cleanup.
        }
      } catch {
        guard session === s, take == serial else { return }
        reconnect()
      }
    }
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
    let dec = MicDecoder(bridge)
    decoder = dec
    do {
      try bridge.ensureRunning()
      stream = try s.startRealtime(fileId: id, discardFrames: true,
        onRefused: { [weak self] _ in
          Task { @MainActor in
            guard let self, self.liveID == id, self.take == serial else { return }
            self.reconnect()
          }
        }, onFrame: { _, frame in dec.feed(frame) })
      activity = ProcessInfo.processInfo.beginActivity(
        options: .userInitiatedAllowingIdleSystemSleep, reason: "Soundcore microphone")
      note = "正在等待实时音频"
    } catch {
      cleanupID = nil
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
        let sample = self.link.sync { dec.lastSample }
        if self.stream == nil || self.now - (sample ?? self.started) > 6 {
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
      link.sync { decoder?.lastSample != nil }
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
      stopping = false
      armed = inventoryKnown
      busy = verified
      note = verified ? "正在核对临时录音…" : "收音结束 · 设备保留录音"
      render()
      guard verified else { return }
      defer {
        if session === s && take == serial { busy = false; render() }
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
        if session === s && take == serial { note = "未确认清理结果 · 请检查设备" }
      }
    }
  }
}
