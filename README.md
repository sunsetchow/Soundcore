# Soundcore Manager（安克录音豆）

**soundcore Work**（安克 AI 录音豆 / **D3200**）本地管理 App，基于逆向出的设备协议（见 [`PROTOCOL.md`](PROTOCOL.md)）用 Flutter 实现，脱离飞书 App 独立使用：BLE 配对连接、录音管理、AI 实时/批量转写、Wi‑Fi SoftAP 批量导出。

> **⚠️ 新改动待真机测试**：针对 soundcore Work 固件 `03.56` / `03.66+` 新增的 BLE 绑定密钥认证（`0B/87 → 0B/88` 密钥绑定、`0B/8B` 会话认证、`0B/03` 账号邮箱以及 Android `btsnoop_hci.log` 导入提取）目前仅通过单元测试，**尚未在真机上完成端到端验证**。欢迎升级到新固件的用户在 [Issue #9](https://github.com/tacshi/Soundcore/issues/9) 中反馈真机测试结果。

## Mac 外置麦克风（本地合并版）

1. 确认 Mac 已有 [BlackHole 2ch](https://existential.audio/blackhole/)。先退出独立的 BeanMic 和其他版本的 Soundcore Manager，以免同时连接同一台录音豆。
2. 启动后菜单栏会显示麦克风图标，带斜线表示外置麦克风关闭。点击图标选择「开启外置麦克风」，或在 Soundcore Manager 连接录音豆，打开「设置 → Mac 外置麦克风 → 录音豆 → BlackHole 2ch」。此项默认关闭，开启后会记住选择。开启开关本身不会启动录音。
3. 在听写或会议应用的麦克风列表选择 BlackHole 2ch，扬声器仍选择耳机或正常输出设备。
4. 按录音豆按键，或从菜单栏麦克风图标选择「开始录音」。显示「正在收音」代表已收到并解码音频。暂停或停止录音后收音也会停止。关闭主窗口会保留菜单栏控制，退出应用请用 ⌘Q。
5. 仅关闭外置麦克风不会停止设备录音。要结束录音，请选择菜单中的停止选项。

**轻量麦克风**。已绑定且连接空闲时，在菜单栏选择「切换到轻量麦克风…」。管理界面会退出，原生 Swift 进程重新连接录音豆，不启动 Flutter、转写、文件同步或本地录音。按录音豆按键或选「开始收音」即可使用。音频仅通过固定大小的缓冲区送入 BlackHole 2ch。未开启清理时，录音保留在录音豆上，回到完整版后可能按设置自动传输。

- 从菜单开始收音后，如果 600 毫秒内没有收到新录音通知，轻量版会保持蓝牙连接，最多核对 3 次设备状态和最新录音。通过查询接入的录音会保留在录音豆上。仍无法确认时，可再次点「开始收音」接入正在录制的文件。
- 轻量版菜单中的「查看日志」（⌘L）会打开本地的 `LightweightMic.log`。日志记录蓝牙、收音、输出和清理状态，不含音频、转写文本、设备标识或密钥。当前文件和一份历史文件各最多 1 MiB，位于应用沙盒的 `Library/Logs/Soundcore Manager/`。
- 在轻量模式的麦克风菜单中选择「搜索并重新连接」（⌘R），可跳过自动重试等待。若系统没有已连接的录音豆，会主动扫描 6 秒，仅连接已绑定的设备。收音期间手动重连需确认，麦克风输出会短暂中断，本次录音保留在设备上。
- 收音停止后，在菜单栏选择「返回完整版 · 录音与转写」。应用记住菜单选择的模式。按住 Option 启动可直接打开完整版。
- 完整版点红色关闭按钮或按 ⌘W 会收起窗口，正在进行的录音和转写继续运行，仍使用完整版内存。请从菜单栏选择退出以结束后台进程。

**临时收音（默认关闭）**。在菜单栏或「设置 → Mac 外置麦克风」勾选「结束后清理临时录音」。轻量模式直接使用此选项。完整版开启外置麦克风后，菜单栏显示「开始临时收音」。设备实体按键和应用内的开始操作同样适用。普通模式照常保存录音，按原设置转写。

- 临时收音通过内存转发至 BlackHole 2ch，不创建本地录音，也不启动 Manager 的自动转写。录音豆仍会在收音时创建文件。开启选项不会追溯已经开始的录音。
- 完整停止后至少等待 1.2 秒，确认本次新文件通知、实际收音、相同设备、空闲状态和最新文件列表。只有设备时长不超过本次收音时长加 8 秒时，才对该编号发出永久删除指令。收到成功回执后再次核对文件列表，结果显示在菜单和设置页。
- 录音中关闭选项会取消清理。暂停、掉线、用户开始新录音或无法核实时跳过删除。保留下来的设备文件仍受普通自动传输设置控制。退出应用前请等清理完成。

麦克风分支在本机解码并输出 48 kHz 音频。已绑定设备意外断开后，沿用 Manager 的蓝牙重连流程。系统找不到 BlackHole 时会等待驱动恢复，不切换到扬声器。

本地构建可运行 `flutter build macos --release --no-tree-shake-icons`。音频桥和 Opus 解码器改编自 [BeanMic f36a6fa](https://github.com/forrestchang/beanmic/tree/f36a6fa)（Apache-2.0），声明与许可证位于 macos/Runner/BeanMic-NOTICE.txt 和 BeanMic-LICENSE.txt，并随应用分发。

## 支持平台

| 平台 | 状态 |
|------|------|
| Android | BLE 扫描 / GATT |
| iOS | BLE 扫描 / GATT |
| macOS | BLE 扫描 / GATT（需 Bluetooth entitlement） |

## 功能

- **首页**：浏览本地与设备端录音，下拉刷新、长按批量选择；点开详情阅读全文、翻译、播放、分享或重命名
- **录音详情**：实时转写与保存后的文本使用同一详情页；返回首页不停止录音，暂停后保留当前页面。向上滚动可阅读旧内容，点「最新内容」恢复跟随
- **设备**：电量（耳机 + 充电盒）、录音控制、配对绑定 / 解绑、固件 `03.56+` 密钥绑定与导入（`0B/8B` 认证，待真机测试）、恢复出厂设置
- **设置**：选择 Apple 设备端、Soniox、MOSS 或 ElevenLabs、准备语言、自动转写、API Key 管理与诊断日志
- **扫描**：首页顶部按钮触发底部弹窗（非独立 Tab）搜索并连接 BLE 设备
- **Wi‑Fi 批量导出**：SoftAP 直连 + AES 解密，导出文件本地播放
- **iPhone 操作按钮**：从锁屏或其他 App 打开本应用，并让已绑定的 D3200 立即开始录音

## 配置 iPhone 操作按钮

安装并至少连接一次录音豆后，在支持操作按钮的 iPhone 上打开：

1. **设置 → 操作按钮 → 快捷指令**。
2. 选择 **安克录音豆 → Start Recording**。
3. 长按操作按钮。App 会打开；如果录音豆暂时离线，会先自动重连再开始录音。

录音已经进行时再次运行快捷指令只会回到当前实时会话，不会重复发送开始命令。若 30 秒内找不到已绑定设备，请唤醒并靠近录音豆后重试。

## 项目结构

```
lib/
├── ai/          # 语音服务（实时流式 + 批量文件）
├── audio/       # Ogg/Opus 封装、Opus→PCM 解码
├── ble/         # 扫描广播解析、GATT 服务、离线文件拉取、实时音频流
├── crypto/      # 设备端 ECDH / AES 会话加解密、0B/8B 认证与 btsnoop 密钥提取
├── protocol/    # 帧格式、命令字、数据模型
├── state/       # Provider 状态：设备连接、录音、转写、导出目录、App 设置
├── theme/       # 主题与配色
├── ui/          # 首页 / 设备 / 设置页面与组件
└── wifi/        # SoftAP 连接与批量导出服务
```

## 运行

```bash
# macOS（推荐用脚本）
./scripts/debug-mac.sh              # flutter run -d macos --debug
./scripts/debug-mac.sh --build-only # 仅构建 debug .app
./scripts/debug-mac.sh --open       # 构建 debug .app 并打开

# 其他平台
flutter run -d ios
flutter run -d android
```

## 构建

```bash
# macOS release + DMG → dist/soundcore-manager-<version>-macos.dmg
./scripts/build-dmg.sh
./scripts/build-dmg.sh --open       # 构建后在 Finder 中显示 DMG
./scripts/build-dmg.sh --skip-build # 打包已有的 Release .app

# iOS 真机安装（Xcode 签名）
./scripts/install-ios.sh

flutter build ios
flutter build apk   # 或 appbundle
```

## 测试

```bash
flutter test
```

覆盖协议帧编解码、设备加解密、Opus/Ogg 处理、导出目录、STT 数据模型等核心逻辑（`test/`）。

## 说明

- **Apple 设备端处理**（iOS 26+，取决于设备和语言）：D3200 实时音频与已保存录音可在 iPhone 上转写；支持实时单向翻译及已有转写文本的翻译。实时录音语言在设置中选择；已有录音可在转写或重新转写时选择语言，并按提示下载资源。Apple 处理失败不会自动切换到云端。面对面双向交流使用 Soniox。
- **ElevenLabs 转写**（可选）：在设置中填写 ElevenLabs API Key，或设置环境变量 `ELEVENLABS_API_KEY`。支持实时与已保存录音转写、自动或指定语言和说话人区分。
- **Soniox 转写**（可选）：实时或批量生成转写。
  - 实时路径：BLE Opus → PCM16 → 对应服务商 WebSocket STT。
  - 批量路径：通过 Soniox 异步 Files API 上传 Ogg 文件。
  - Key 配置：`export SONIOX_API_KEY=…` 后重启 App，或在设置页粘贴保存。
- **Wi‑Fi SoftAP 批量导出 + 解密**：BLE 连接后先做 ECDH 握手（`0x2E/0x01`）生成会话密钥；导出时打开设备 SoftAP → 加入 → WebSocket 拉取，每 160 字节分片用 `1A07` 头（`soundcored3200` magic）中的单文件密钥做 AES‑CTR 解密。导出文件保存在 `Documents/AnkerRecorder/exports` 下，命名为 `{fileId}.opus`（握手失败则为 `.opus.bin`）。本地**播放**使用 `just_audio` 播放已导出文件。
- 设备协议细节（服务/特征 UUID、命令字、加密流程等）见 [`PROTOCOL.md`](PROTOCOL.md)。
- 请保持蓝牙开启；旧版 Android 扫描需授予定位权限。
- 录音进行中修改处理服务、模式或语言，将在下次录音生效。已有 Soniox 配置会保留；支持 Apple 处理且未配置 Soniox 的新设置优先选择 Apple。

## 许可证

本项目基于 [MIT License](LICENSE) 开源。
