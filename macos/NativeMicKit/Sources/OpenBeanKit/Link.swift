// SPDX-License-Identifier: Apache-2.0

import CoreBluetooth
import Foundation

public enum LinkError: Error, CustomStringConvertible {
    case bluetooth(String)
    case timeout(String)
    case disconnected
    case missing(String)

    public var description: String {
        switch self {
        case let .bluetooth(s): return "蓝牙不可用：\(s)"
        case let .timeout(s): return "超时：\(s)"
        case .disconnected: return "连接断开"
        case let .missing(s): return "没找到 \(s)"
        }
    }
}

public struct Discovered {
    public let peripheral: CBPeripheral
    public let name: String
    public let rssi: Int
    public let mac: String?
    public let bound: Bool?
    public let serviceMatch: Bool
    public let manufacturer: [UInt8]
}

public enum UUIDs {
    public static let service = CBUUID(string: "020CF5DA-0000-1000-8000-00805F9B34FB")
    public static let write = CBUUID(string: "00007777-0000-1000-8000-00805F9B34FB")
    public static let notify = CBUUID(string: "00008888-0000-1000-8000-00805F9B34FB")
}

/// CoreBluetooth 薄封装。所有状态只在 `q` 上读写。
public final class Link: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, TransferChannel, @unchecked Sendable {
    private let q = DispatchQueue(label: "d3200.ble")
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var assembler = FrameAssembler()
    /// 完整连上（通知已打开）之后才为 true；连接过程中失败/超时导致的断开不算「掉线」
    private var established = false

    private var poweredOn: CheckedContinuation<Void, Error>?
    private var connecting: CheckedContinuation<Void, Error>?
    private var found: [UUID: Discovered] = [:]
    private var waiters: [(id: Int, match: (Packet) -> Bool, cont: CheckedContinuation<Packet, Error>)] = []
    private var nextWaiter = 0
    /// 先登记、后等的帧（见 latch）
    private var latches: [(match: (Packet) -> Bool, latch: Latch)] = []

    /// 每收到一帧都会在 BLE 队列上回调（用于收文件分片这类连续数据）。
    public var onPacket: ((Packet) -> Void)?
    /// 常驻：每一帧都会回调（按键、充电这类设备主动发的事件从这里拿），与传输用的 onPacket 互不影响
    public var onEvent: ((Packet) -> Void)?
    /// 连接断开（BLE 队列上回调）
    public var onDisconnect: (() -> Void)?
    public var verbose = false
    /// 连接过程的日志（GATT 已连接、服务、通知、断开…）交给谁；不设就写标准错误（命令行和 Mac App 一直是这样）。
    /// iOS 版设成写进 App 的日志文件，在「设置 → 日志」里看。BLE 队列上回调
    public var logHandler: ((String) -> Void)?
    public private(set) var rxBytes = 0
    /// 最近一次收到「没人在收」的文件分片（没有下载在进行，onPacket 为 nil）的时刻：录音豆还在发上一次请求的数据。
    /// 只在 BLE 队列上改；读用 `straySliceAge`
    private var lastStraySlice: Date?
    private var straySlices = 0

    public override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: q)
    }

    #if os(iOS)
    /// iOS：带状态恢复标识建 CBCentralManager。App 被系统结束后，挂着的连接、连上的设备有事件时系统会在后台把 App 拉起来，
    /// 在 `centralManager(_:willRestoreState:)` 里交还当时的设备（取用见 `takeRestored`）
    public init(restoreIdentifier: String) {
        super.init()
        central = CBCentralManager(delegate: self, queue: q, options: [CBCentralManagerOptionRestoreIdentifierKey: restoreIdentifier])
    }

    /// 系统恢复时交还的设备（第一个是我们的录音豆）
    private var restored: [CBPeripheral] = []

    public func centralManager(_ c: CBCentralManager, willRestoreState dict: [String: Any]) {
        let ps = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        restored = ps
        for p in ps { p.delegate = self }
        log("系统恢复了蓝牙状态：\(ps.map { "\($0.identifier.uuidString) 状态 \($0.state.rawValue)" }.joined(separator: "，"))")
    }

    /// 取走系统恢复时交还的设备（取一次就清掉）
    public func takeRestored() -> [CBPeripheral] {
        q.sync { defer { restored = [] }; return restored }
    }

    /// 取消挂着的 connect（iOS 的 connect 可以不超时，「忘掉这台设备」时要能叫停）
    public func cancelConnect() {
        q.sync {
            stopAssistScan()
            if let p = peripheral { central.cancelPeripheralConnection(p) }
            finishConnect(.failure(LinkError.disconnected))
        }
    }
    #endif

    // MARK: 准备

    public func waitPoweredOn() async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            q.async {
                if self.central.state == .poweredOn { c.resume(); return }
                self.poweredOn = c
                // 偶发：系统蓝牙服务十几秒才回报状态
                self.q.asyncAfter(deadline: .now() + 20) {
                    guard let p = self.poweredOn else { return }
                    self.poweredOn = nil
                    p.resume(throwing: LinkError.bluetooth(self.stateName))
                }
            }
        }
    }

    private var stateName: String {
        switch central.state {
        case .unauthorized: return "没有蓝牙权限（系统设置 → 隐私与安全性 → 蓝牙，给运行这个命令的 App 打开）"
        case .poweredOff: return "蓝牙已关闭"
        case .unsupported: return "不支持"
        default: return "状态 \(central.state.rawValue)"
        }
    }

    public func centralManagerDidUpdateState(_ c: CBCentralManager) {
        guard let p = poweredOn else { return }
        if c.state == .poweredOn { poweredOn = nil; p.resume() }
        else if c.state == .unauthorized || c.state == .unsupported || c.state == .poweredOff {
            poweredOn = nil; p.resume(throwing: LinkError.bluetooth(stateName))
        }
    }

    // MARK: 扫描

    /// 扫描 `seconds` 秒。`all` 为 true 时也返回不像 D3200 的有名设备，便于排查。
    /// `services`：只扫这些服务（iOS 在后台必须这样，`nil` 在后台什么都收不到）；Mac 不传
    public func scan(seconds: Double, all: Bool = false, services: [CBUUID]? = nil) async -> [Discovered] {
        q.sync { found = [:]; central.scanForPeripherals(withServices: services, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]) }
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
        return q.sync {
            central.stopScan()
            defer { found.removeAll() }
            return found.values.filter { all || $0.serviceMatch || $0.name.lowercased().contains("soundcore") }
                .sorted { $0.rssi > $1.rssi }
        }
    }

    public func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral,
                               advertisementData ad: [String: Any], rssi: NSNumber) {
        let services = (ad[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? [])
            + (ad[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID] ?? [])
            + Array((ad[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] ?? [:]).keys)
        let match = services.contains { $0 == UUIDs.service || $0.uuidString.uppercased().contains("F5DA") }
        let mfr = (ad[CBAdvertisementDataManufacturerDataKey] as? Data).map { Array($0) } ?? []
        let name = (ad[CBAdvertisementDataLocalNameKey] as? String) ?? p.name ?? ""
        guard match || !name.isEmpty else { return }
        var mac: String?
        var bound: Bool?
        if match, mfr.count >= 7 {
            mac = mfr[0..<6].map { String(format: "%02X", $0) }.joined(separator: ":")
            bound = (mfr[6] & 0x80) != 0
        }
        found[p.identifier] = Discovered(peripheral: p, name: name, rssi: rssi.intValue, mac: mac,
                                         bound: bound, serviceMatch: match, manufacturer: mfr)
    }

    /// 之前连过的设备，直接用系统记住的 identifier 取回来。
    public func retrieve(_ id: UUID) -> CBPeripheral? {
        q.sync { central.retrievePeripherals(withIdentifiers: [id]).first }
    }

    /// 系统里已经连着（例如在系统蓝牙里配对、或其它进程连着）的录音豆，不广播也能直接取回来。
    public func retrieveConnected() -> [CBPeripheral] {
        q.sync { central.retrieveConnectedPeripherals(withServices: [UUIDs.service]) }
    }

    // MARK: 连接

    /// `scanAssist`：连接挂着的同时开着扫描。按系统记住的 identifier 直连时，系统要先收到设备的广播才连得上；
    /// 新启动的进程里光等常常 8 秒都等不到（开发版日志里启动后的直连约八成超时，改扫描后几秒就连上），
    /// 主动扫描让系统更快看到广播。连上、失败或超时都会停掉扫描。
    ///
    /// `timeout` 为 nil：不超时（iOS：挂着等录音豆进范围，系统在后台也会连上）。`scanServices`：辅助扫描只扫这些服务
    /// （iOS 后台必须指定）；Mac 都不传，行为不变
    public func connect(_ p: CBPeripheral, timeout: Double? = 25, scanAssist: Bool = false, scanServices: [CBUUID]? = nil) async throws {
        // CBUUID 不是 Sendable，但创建后不可变，带进 BLE 队列没问题
        nonisolated(unsafe) let scanServices = scanServices
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            q.async {
                self.peripheral = p
                self.writeChar = nil
                self.assembler = FrameAssembler()
                p.delegate = self
                self.connecting = c
                #if os(iOS)
                // 系统恢复时交还的、已经连着的设备：不用再连，直接重新发现服务、打开通知
                if p.state == .connected {
                    self.log("设备已经连着（系统恢复），重新发现服务…")
                    p.discoverServices(nil)
                } else {
                    self.central.connect(p)
                }
                #else
                self.central.connect(p)
                #endif
                if scanAssist {
                    self.assistScanning = true
                    self.central.scanForPeripherals(withServices: scanServices, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
                }
                guard let timeout else { return }
                self.q.asyncAfter(deadline: .now() + timeout) {
                    guard let c = self.connecting else { return }
                    self.connecting = nil
                    self.stopAssistScan()
                    self.central.cancelPeripheralConnection(p)
                    c.resume(throwing: LinkError.timeout("连接 / 发现服务"))
                }
            }
        }
    }

    private var assistScanning = false
    private func stopAssistScan() {
        guard assistScanning else { return }
        assistScanning = false
        central.stopScan()
    }

    private func finishConnect(_ r: Result<Void, Error>) {
        guard let c = connecting else { return }
        connecting = nil
        stopAssistScan()
        if case .success = r { established = true }
        c.resume(with: r)
    }

    public func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        log("GATT 已连接，发现服务…")
        stopAssistScan()
        p.discoverServices(nil)
    }

    public func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        finishConnect(.failure(error ?? LinkError.disconnected))
    }

    public func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        log("断开：\(error?.localizedDescription ?? "正常")")
        finishConnect(.failure(LinkError.disconnected))
        if p.identifier == peripheral?.identifier, established {
            established = false
            onDisconnect?()
        }
        let w = waiters
        waiters = []
        w.forEach { $0.cont.resume(throwing: LinkError.disconnected) }
    }

    public func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        let services = p.services ?? []
        log("服务：" + services.map(\.uuid.uuidString).joined(separator: ", "))
        // D3200 服务排前面
        for s in services.sorted(by: { a, _ in a.uuid == UUIDs.service }) {
            p.discoverCharacteristics(nil, for: s)
        }
        if services.isEmpty { finishConnect(.failure(LinkError.missing("GATT 服务"))) }
    }

    public func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        for ch in s.characteristics ?? [] {
            if verbose { log("  \(s.uuid) / \(ch.uuid) props=\(ch.properties.rawValue)") }
            if ch.uuid == UUIDs.write, writeChar == nil { writeChar = ch }
            if ch.uuid == UUIDs.notify, ch.properties.contains(.notify) || ch.properties.contains(.indicate) {
                p.setNotifyValue(true, for: ch)
            }
        }
    }

    public func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor ch: CBCharacteristic, error: Error?) {
        if let error { finishConnect(.failure(error)); return }
        guard ch.uuid == UUIDs.notify, ch.isNotifying else { return }
        if writeChar == nil { finishConnect(.failure(LinkError.missing("写特征 …7777…"))); return }
        log("通知已打开，MTU 写入上限 \(p.maximumWriteValueLength(for: .withoutResponse)) 字节")
        finishConnect(.success(()))
    }

    // MARK: 收发

    public func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        guard ch.uuid == UUIDs.notify, let v = ch.value else { return }
        rxBytes += v.count
        for pkt in assembler.feed(Array(v)) {
            // 普通音频片太多不打印；1A/12（可能是重点标记）照常打印
            if verbose, !(Rx.isTransport(pkt) && pkt.id == Rx.fileSlice) {
                log("\(pkt)  \(pkt.raw.prefix(48).hex)\(pkt.raw.count > 48 ? " …" : "")")
            }
            if onPacket == nil, Rx.isTransport(pkt), pkt.id == Rx.fileSlice || pkt.id == Rx.fileSliceMark {
                lastStraySlice = Date()
                straySlices += 1
            }
            onPacket?(pkt)
            onEvent?(pkt)
            for l in latches where l.latch.packet == nil && l.match(pkt) { l.latch.packet = pkt }
            if let idx = waiters.firstIndex(where: { $0.match(pkt) }) {
                waiters.remove(at: idx).cont.resume(returning: pkt)
            }
        }
    }

    public func send(_ frame: [UInt8]) throws {
        try q.sync { try sendOnQueue(frame) }
    }

    /// 发一条命令并等第一条满足 `match` 的回包。
    public func request(_ frame: [UInt8], timeout: Double = 6, label: String,
                        match: @escaping (Packet) -> Bool) async throws -> Packet {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Packet, Error>) in
            q.async {
                let id = self.nextWaiter
                self.nextWaiter += 1
                self.waiters.append((id, match, c))
                do { try self.sendOnQueue(frame) } catch {
                    self.waiters.removeAll { $0.id == id }
                    c.resume(throwing: error)
                    return
                }
                self.q.asyncAfter(deadline: .now() + timeout) {
                    guard let i = self.waiters.firstIndex(where: { $0.id == id }) else { return }
                    self.waiters.remove(at: i).cont.resume(throwing: LinkError.timeout(label))
                }
            }
        }
    }

    /// 只等不发。
    public func wait(timeout: Double, label: String, match: @escaping (Packet) -> Bool) async throws -> Packet {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Packet, Error>) in
            q.async {
                let id = self.nextWaiter
                self.nextWaiter += 1
                self.waiters.append((id, match, c))
                self.q.asyncAfter(deadline: .now() + timeout) {
                    guard let i = self.waiters.firstIndex(where: { $0.id == id }) else { return }
                    self.waiters.remove(at: i).cont.resume(throwing: LinkError.timeout(label))
                }
            }
        }
    }

    /// 一个登记好的等待：登记之后到的第一条匹配帧会被记住
    public final class Latch: @unchecked Sendable {
        fileprivate var packet: Packet?
    }

    /// 先登记、后等：发命令之前登记，命令的后续帧（比如结束录音回包之后紧跟的 1A/0A）来得再快也不会错过。
    /// 登记之后要用 `value(of:timeout:)` 取，取完就注销。
    public func latch(match: @escaping (Packet) -> Bool) -> Latch {
        q.sync {
            let l = Latch()
            latches.append((match, l))
            return l
        }
    }

    /// 等登记过的帧，最多 `timeout` 秒：到了返回这一帧，超时返回 nil。之后不再记录。
    public func value(of l: Latch, timeout: Double) async -> Packet? {
        let end = Date().addingTimeInterval(timeout)
        while true {
            let p = q.sync { l.packet }
            if p != nil || Date() >= end {
                q.sync { latches.removeAll { $0.latch === l } }
                return p
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func sendOnQueue(_ frame: [UInt8]) throws {
        guard let p = peripheral, let ch = writeChar, p.state == .connected else { throw LinkError.disconnected }
        if verbose { log("TX \(frame.hex)") }
        let type: CBCharacteristicWriteType = ch.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        let chunk = max(20, p.maximumWriteValueLength(for: type))
        for start in stride(from: 0, to: frame.count, by: chunk) {
            p.writeValue(Data(frame[start..<min(start + chunk, frame.count)]), for: ch, type: type)
        }
    }

    /// 现在一次能写多少字节（没连着为 nil）。刚连上、MTU 还没协商完时是 20
    public var writeLimit: Int? {
        q.sync {
            guard let p = peripheral, let ch = writeChar, p.state == .connected else { return nil }
            return p.maximumWriteValueLength(for: ch.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse)
        }
    }

    /// 等写入上限超过 20 字节（MTU 协商完），最多等 `timeout` 秒；返回最后看到的上限
    public func waitForWriteLimit(timeout: Double = 3) async -> Int? {
        let deadline = Date().addingTimeInterval(timeout)
        while !Task.isCancelled {
            let n = writeLimit
            if n == nil || n! > 20 || Date() >= deadline { return n }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return nil
    }

    /// 放掉这条连接，不回调 `onDisconnect`（连接还没建立好、握手没成功时用：调用方自己的重试会重新连，
    /// 不该再被当成一次掉线）
    public func dropConnection() {
        q.sync {
            established = false
            // Local adaptation: cancel an in-flight search or pending power
            // wait immediately when the user replaces this connection.
            if central.isScanning { central.stopScan() }
            assistScanning = false
            found.removeAll()
            let waiting = poweredOn
            poweredOn = nil
            waiting?.resume(throwing: CancellationError())
            finishConnect(.failure(CancellationError()))
            if let p = peripheral { central.cancelPeripheralConnection(p) }
        }
    }

    /// 在 BLE 队列上执行一段代码（给 onPacket 回调之外的状态读写用）。
    public func sync<T>(_ body: () throws -> T) rethrows -> T { try q.sync(execute: body) }

    /// 离上次收到没人在收的文件分片过了多少秒（没收到过为 nil），和累计收到几包这样的分片
    public func straySliceAge(now: Date = Date()) -> (age: Double?, count: Int) {
        q.sync { (lastStraySlice.map { now.timeIntervalSince($0) }, straySlices) }
    }

    /// 连着、通知已打开。只在 `sync` 里读
    public var isConnected: Bool { established && peripheral?.state == .connected }

    /// 实验用：开 / 关通知特征的订阅（不断开连接）
    public func setNotify(_ on: Bool) {
        q.sync {
            guard let p = peripheral else { return }
            for sv in p.services ?? [] { for ch in sv.characteristics ?? [] where ch.uuid == UUIDs.notify { p.setNotifyValue(on, for: ch) } }
        }
    }

    public func disconnect() {
        q.sync { if let p = peripheral { central.cancelPeripheralConnection(p) } }
    }

    private func log(_ s: String) {
        if let logHandler { logHandler(s); return }
        FileHandle.standardError.write(Data("  · \(s)\n".utf8))
    }
}
