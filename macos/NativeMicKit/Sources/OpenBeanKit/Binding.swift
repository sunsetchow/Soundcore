// SPDX-License-Identifier: Apache-2.0
// Adapted from verkyyi's binding-key authentication in imraywang/openbean#3
// (Apache-2.0), with protocol notes from tacshi/Soundcore.

import Foundation
import Security

/// 读取已有的合法设备绑定授权（`d3200-auth.json`），仅用于 `0B/8B`（及可选 `0B/03`）连接认证。
///
/// 刻意不包含绑定（`0B/87`）、解绑、重置、密钥提取或绕过认证逻辑：
/// 保留用户现有的官方 App 绑定和设备录音。
public struct BindingCredentials: Equatable, Sendable {
    public enum LoadStatus: Equatable, Sendable {
        case loaded(BindingCredentials, source: URL)
        case missing(searched: [URL])
        case invalid(source: URL, reason: String)
    }

    /// 绑定时约定的账号标识（官方 App 通常为 40 字节 ASCII hex）。
    public let accountId: String
    /// 32 字节持久化绑定密钥：`HKDF-SHA256(shared_secret, salt=010203, info=010203, len=32)`。
    public let key: [UInt8]
    /// 可选：与绑定关联的账号邮箱；仅当配置文件显式提供时才会发送 `0B/03`。
    public let email: String?

    public init(accountId: String, key: [UInt8], email: String? = nil) {
        self.accountId = accountId
        self.key = key
        self.email = email
    }

    /// BeanMic 自有目录中的授权文件路径：`~/.local/share/beanmic/d3200-auth.json`。
    public static var beanMicURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/beanmic/d3200-auth.json")
    }

    /// OpenBean 标准授权文件路径：`~/Library/Application Support/openbean/d3200-auth.json`。
    public static var openBeanURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("openbean/d3200-auth.json")
    }

    /// 默认查找顺序：`BEANMIC_AUTH_FILE`（若设置）→ BeanMic 目录 → OpenBean 目录。
    public static func defaultSearchURLs(environment: [String: String] = ProcessInfo.processInfo.environment) -> [URL] {
        var urls: [URL] = []
        if let custom = environment["BEANMIC_AUTH_FILE"]?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            let expanded = (custom as NSString).expandingTildeInPath
            urls.append(URL(fileURLWithPath: expanded))
        }
        urls.append(beanMicURL)
        urls.append(openBeanURL)
        return urls
    }

    /// 从单个 JSON 文件解析授权：`{"accountId": "...", "bindingKeyHex": "...64 hex...", "email": "optional"}`。
    /// 缺失或格式不合法时返回 nil，绝不崩溃、绝不改写原文件。
    public static func load(from url: URL) -> BindingCredentials? {
        switch parse(from: url) {
        case let .loaded(creds, _): return creds
        case .missing, .invalid: return nil
        }
    }

    /// 按优先级读取第一个存在的授权文件，保留缺失或格式无效的诊断原因。
    public static func loadFirst(from urls: [URL] = defaultSearchURLs()) -> LoadStatus {
        for url in urls where FileManager.default.fileExists(atPath: url.path) {
            return parse(from: url)
        }
        return .missing(searched: urls)
    }

    private static func parse(from url: URL) -> LoadStatus {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .missing(searched: [url])
        }
        guard let data = try? Data(contentsOf: url) else {
            return .invalid(source: url, reason: "无法读取文件（检查文件权限）")
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .invalid(source: url, reason: "不是合法 JSON 对象")
        }
        guard let acc = obj["accountId"] as? String, !acc.isEmpty, acc.utf8.count <= 250 else {
            return .invalid(source: url, reason: "缺少合法的 accountId（1~250 字节）")
        }
        guard let hex = obj["bindingKeyHex"] as? String else {
            return .invalid(source: url, reason: "缺少 bindingKeyHex")
        }
        // 按 UTF-8 字节逐位解析 hex，避免多字节非 ASCII 字符导致索引越界
        let digits = Array(hex.utf8).map(Self.nibble)
        guard digits.count == 64, digits.allSatisfy({ $0 != nil }) else {
            return .invalid(source: url, reason: "bindingKeyHex 必须为 64 位十六进制字符（32 字节）")
        }
        let key = stride(from: 0, to: 64, by: 2).map { (digits[$0]! << 4) | digits[$0 + 1]! }
        let rawEmail = (obj["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let email = (rawEmail?.isEmpty == false && rawEmail!.utf8.count <= 250) ? rawEmail : nil
        return .loaded(BindingCredentials(accountId: acc, key: key, email: email), source: url)
    }

    private static func nibble(_ c: UInt8) -> UInt8? {
        switch c {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return c - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return c - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return c - UInt8(ascii: "A") + 10
        default: return nil
        }
    }
}

/// 绑定密钥连接认证（`0B/8B` 与可选 `0B/03`）。命名避开 `SwiftUI.Binding`。
public enum RecorderBinding {
    /// `0B/8B` 回包的单字节结果码。
    public enum AuthResult: Equatable, Sendable, CustomStringConvertible {
        case ok            // 0x00：已通过
        case rejected      // 0xFF：密钥不匹配或设备时钟偏差过大
        case noKeyOnDevice // 0xFD：设备当前未存储绑定密钥
        case other(UInt8)  // 0xFE 及其他状态码

        public init(code: UInt8) {
            switch code {
            case 0x00: self = .ok
            case 0xFF: self = .rejected
            case 0xFD: self = .noKeyOnDevice
            default: self = .other(code)
            }
        }

        public var description: String {
            switch self {
            case .ok: return "ok(0x00)"
            case .rejected: return "rejected(0xFF)"
            case .noKeyOnDevice: return "noKeyOnDevice(0xFD)"
            case let .other(code): return String(format: "other(0x%02X)", code)
            }
        }
    }

    /// 可选 `0B/03` 载荷：`[len_1B] [email_UTF8]`。
    public static func accountEmailPayload(_ email: String) -> [UInt8] {
        let bytes = Array(email.utf8.prefix(250))
        return [UInt8(bytes.count)] + bytes
    }

    /// `0B/8B` 载荷：`[len(ct)] | AES-256-CTR(key, nonce, accountId || timestamp_u32_LE) | [0x10] | nonce(16)`。
    /// 40 字节 `accountId` 时总长 62 字节（首字节 `0x2C`）。
    public static func authPayload(_ c: BindingCredentials, timestamp: UInt32, nonce: [UInt8]) throws -> [UInt8] {
        let ct = try AESCTR.apply(key: c.key, iv: nonce, data: Array(c.accountId.utf8) + u32le(timestamp))
        return [UInt8(ct.count)] + ct + [UInt8(nonce.count)] + nonce
    }
}

extension D3200Session {
    /// 若本机存在合法的已有授权文件，则在当前 BLE 连接上执行 `0B/8B` 认证（有 `email` 时先发可选 `0B/03`）。
    /// 未配置授权文件时不发任何认证帧，完全不改变旧固件（如 04.82 / 04.92）或未授权连接行为。
    @discardableResult
    public func authenticateIfConfigured(
        loadStatus: BindingCredentials.LoadStatus = BindingCredentials.loadFirst()
    ) async -> RecorderBinding.AuthResult? {
        authLoadStatus = loadStatus
        authResult = nil
        guard case let .loaded(creds, _) = loadStatus else { return nil }

        if let email = creds.email {
            _ = try? await link.request(Cmd.accountEmail(email), timeout: 4, label: "0B/03 账号声明") {
                $0.type == Rx.accountEmail.0 && $0.id == Rx.accountEmail.1
            }
        }

        var nonce = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, nonce.count, &nonce) == errSecSuccess,
              let payload = try? RecorderBinding.authPayload(
                  creds,
                  timestamp: UInt32(Date().timeIntervalSince1970),
                  nonce: nonce
              ),
              let reply = try? await link.request(
                  Cmd.authenticate(payload: payload),
                  timeout: 6,
                  label: "0B/8B 绑定密钥认证",
                  match: { $0.type == Rx.auth.0 && $0.id == Rx.auth.1 }
              ),
              let code = reply.payload.first else {
            return nil
        }
        let result = RecorderBinding.AuthResult(code: code)
        authResult = result
        return result
    }
}
