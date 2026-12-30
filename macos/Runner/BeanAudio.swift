// SPDX-License-Identifier: Apache-2.0

// Adapted for Soundcore Manager from BeanMic f36a6fa, AudioBridge and OpenBeanKit OpusDecoder.
// Changes: exact BlackHole matching, local errors, decoder buffer reuse, naming and logging.
import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation
import os.lock

/// 线程安全低延迟环形缓冲区（音频回调零内存分配）
/// 常驻收音模式下，设备重连或 BLE 突发包可能一次性送来多帧历史音频；
/// 通过设置紧致的高水位上限（250ms），一旦积压超过阈值立刻裁回 100ms，
/// 既给 BLE 抖动留足缓冲，又防止缓冲区长期滞后 1~2 秒导致尾音被吞。
final class AudioRingBuffer {
    private var lock = os_unfair_lock()
    private var storage: [Float]
    private var readIndex = 0
    private var writeIndex = 0
    private var count = 0
    private let capacity: Int
    private let highWaterMark: Int
    private let trimTarget: Int
    private var pulledNonZeroSamples: Int = 0
    private var trimmedSamplesTotal: Int = 0

    /// 48kHz 单声道：capacity=300ms (14400)，超过 250ms (12000) 自动裁回 100ms (4800)
    init(capacity: Int = 14_400, highWaterMark: Int = 12_000, trimTarget: Int = 4_800) {
        self.capacity = capacity
        self.highWaterMark = min(highWaterMark, capacity)
        self.trimTarget = min(trimTarget, self.highWaterMark)
        self.storage = [Float](repeating: 0, count: capacity)
    }

    func clear() {
        os_unfair_lock_lock(&lock)
        readIndex = 0
        writeIndex = 0
        count = 0
        pulledNonZeroSamples = 0
        trimmedSamplesTotal = 0
        os_unfair_lock_unlock(&lock)
    }

    func consumeStats() -> (pulled: Int, trimmed: Int, bufferedMs: Double) {
        os_unfair_lock_lock(&lock)
        let pulled = pulledNonZeroSamples
        let trimmed = trimmedSamplesTotal
        let ms = Double(count) / 48.0
        pulledNonZeroSamples = 0
        trimmedSamplesTotal = 0
        os_unfair_lock_unlock(&lock)
        return (pulled, trimmed, ms)
    }

    func push(_ samples: UnsafeBufferPointer<Float>, gain: Float = 2.0) -> Float {
        var rawPeak: Float = 0
        os_unfair_lock_lock(&lock)
        for s in samples {
            let a = abs(s)
            if a > rawPeak { rawPeak = a }
            if count == capacity {
                readIndex = (readIndex + 1) % capacity
                count -= 1
                trimmedSamplesTotal += 1
            }
            let boosted = max(-1.0, min(1.0, s * gain))
            storage[writeIndex] = boosted
            writeIndex = (writeIndex + 1) % capacity
            count += 1
        }
        if count > highWaterMark {
            let drop = count - trimTarget
            readIndex = (readIndex + drop) % capacity
            count = trimTarget
            trimmedSamplesTotal += drop
        }
        os_unfair_lock_unlock(&lock)
        return rawPeak
    }

    /// 弹出单声道样本并镜像写入立体声所有输出声道（零内存分配）
    func pop(into audioBufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
        guard !abl.isEmpty else { return }

        os_unfair_lock_lock(&lock)
        let available = min(frameCount, count)
        if let firstData = abl[0].mData?.assumingMemoryBound(to: Float.self) {
            for i in 0..<available {
                firstData[i] = storage[readIndex]
                readIndex = (readIndex + 1) % capacity
            }
            count -= available
            pulledNonZeroSamples += available
            os_unfair_lock_unlock(&lock)

            if available < frameCount {
                for i in available..<frameCount {
                    firstData[i] = 0
                }
            }
            // 将左声道复制到右声道（以及其余声道），确保 BlackHole 2ch 双声道一致
            for ch in 1..<abl.count {
                if let chData = abl[ch].mData?.assumingMemoryBound(to: Float.self) {
                    memcpy(chData, firstData, frameCount * MemoryLayout<Float>.size)
                }
            }
        } else {
            os_unfair_lock_unlock(&lock)
        }
    }
}

/// 直接使用 CoreAudio HALOutput AudioUnit（而非 AVAudioEngine / DefaultOutput）
/// 将音频硬绑定到 BlackHole 2ch：系统切换默认扬声器、插拔显示器或耳机时，
/// 物理上绝不可能误切到 MacBook 扬声器导致外放啸叫回环。
final class AudioBridge {
    let targetName: String
    private let ring = AudioRingBuffer()
    private var audioUnit: AudioComponentInstance?
    private var currentDeviceID: AudioDeviceID?
    private(set) var deviceName: String?
    private var runningFlag = false

    var isRunning: Bool {
        guard runningFlag, let au = audioUnit else { return false }
        var isRun: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let err = AudioUnitGetProperty(
            au,
            kAudioOutputUnitProperty_IsRunning,
            kAudioUnitScope_Global,
            0,
            &isRun,
            &size
        )
        return err == noErr && isRun != 0 && isPinnedToTargetDevice()
    }

    init(targetName: String = "BlackHole 2ch") {
        self.targetName = targetName
    }

    deinit {
        stop()
    }

    static func findOutputDevice(named target: String) -> (id: AudioDeviceID, name: String)? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else { return nil }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
            return nil
        }

        for id in ids {
            guard let name = devicePropertyName(id),
                  name.caseInsensitiveCompare(target) == .orderedSame,
                  hasOutputChannels(id) else { continue }
            return (id, name)
        }
        return nil
    }

    private static func devicePropertyName(_ id: AudioDeviceID) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var name: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &name) { ptr in
            AudioObjectGetPropertyData(id, &addr, 0, nil, &size, ptr)
        }
        return status == noErr ? (name as String) : nil
    }

    private static func hasOutputChannels(_ id: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return false }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return false }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) } > 0
    }

    /// 校验当前 AudioUnit 绑定的输出设备依然是目标虚拟声卡（绝对不是物理扬声器）
    private func isPinnedToTargetDevice() -> Bool {
        guard let au = audioUnit else { return false }
        var actualID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let err = AudioUnitGetProperty(
            au,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &actualID,
            &size
        )
        guard err == noErr,
              let name = Self.devicePropertyName(actualID),
              name.caseInsensitiveCompare(targetName) == .orderedSame else {
            return false
        }
        return true
    }

    /// 确保 BlackHole 2ch 输出端没有被静音或压低（仅操作 BlackHole，不碰任何物理扬声器）
    func ensureDeviceUnmutedAndFullVolume() {
        guard let devID = currentDeviceID,
              let name = Self.devicePropertyName(devID),
              name.caseInsensitiveCompare(targetName) == .orderedSame else { return }

        var mute: UInt32 = 0
        var mAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectSetPropertyData(devID, &mAddr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &mute)

        var vol: Float32 = 1.0
        var vAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectSetPropertyData(devID, &vAddr, 0, nil, UInt32(MemoryLayout<Float32>.size), &vol)
    }

    func ensureRunning() throws {
        if isRunning {
            ensureDeviceUnmutedAndFullVolume()
            return
        }
        NSLog("%@", "检测到 HAL 音频桥接未运行或设备偏移，正在重新绑定 → \(targetName)")
        try rebuildAndStart()
    }

    func start() throws {
        try rebuildAndStart()
    }

    private func rebuildAndStart() throws {
        stopInternal(logStop: false)

        guard let found = Self.findOutputDevice(named: targetName) else {
            throw NSError(domain: "BeanMic.AudioBridge", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "未找到虚拟声卡 \(targetName)"])
        }

        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let comp = AudioComponentFindNext(nil, &desc) else {
            throw NSError(domain: "BeanMic.AudioBridge", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "系统未找到 HALOutput AudioComponent"])
        }

        var auOpt: AudioComponentInstance?
        var err = AudioComponentInstanceNew(comp, &auOpt)
        guard err == noErr, let au = auOpt else {
            throw NSError(domain: "BeanMic.AudioBridge", code: Int(err),
                          userInfo: [NSLocalizedDescriptionKey: "创建 HALOutput 失败 (OSStatus \(err))"])
        }

        func fail(_ step: String, _ status: OSStatus) -> NSError {
            AudioComponentInstanceDispose(au)
            return NSError(domain: "BeanMic.AudioBridge", code: Int(status),
                           userInfo: [NSLocalizedDescriptionKey: "\(step) 失败 (OSStatus \(status))"])
        }

        // 只开启输出（bus 0），关闭输入（bus 1）
        var enableOut: UInt32 = 1
        err = AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0,
                                   &enableOut, UInt32(MemoryLayout<UInt32>.size))
        guard err == noErr else { throw fail("EnableIO(output)", err) }

        var enableIn: UInt32 = 0
        err = AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1,
                                   &enableIn, UInt32(MemoryLayout<UInt32>.size))
        guard err == noErr else { throw fail("EnableIO(input)", err) }

        // 硬绑定到 BlackHole 2ch（HALOutput 绝不会跟随系统默认输出切到扬声器）
        var devID = found.id
        err = AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                   &devID, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard err == noErr else { throw fail("绑定 \(found.name)", err) }

        // 二次校验：确认实际绑定的就是 BlackHole 2ch
        var verifyID: AudioDeviceID = 0
        var verifySize = UInt32(MemoryLayout<AudioDeviceID>.size)
        err = AudioUnitGetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                   &verifyID, &verifySize)
        guard err == noErr,
              verifyID == found.id, let verifyName = Self.devicePropertyName(verifyID),
              verifyName.caseInsensitiveCompare(targetName) == .orderedSame else {
            throw fail("校验目标设备为 \(targetName)", err)
        }

        // 输入给 HALOutput 的渲染格式：48kHz 2ch Float32 非交错
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        err = AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                   &asbd, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        guard err == noErr else { throw fail("设置 48kHz 音频格式", err) }

        // 注册零分配实时渲染回调
        let ringPtr = Unmanaged.passUnretained(ring).toOpaque()
        var cb = AURenderCallbackStruct(
            inputProc: { inRefCon, _, _, _, inNumberFrames, ioData -> OSStatus in
                guard let ioData else { return noErr }
                let ringBuf = Unmanaged<AudioRingBuffer>.fromOpaque(inRefCon).takeUnretainedValue()
                ringBuf.pop(into: ioData, frameCount: Int(inNumberFrames))
                return noErr
            },
            inputProcRefCon: ringPtr
        )
        err = AudioUnitSetProperty(au, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                   &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        guard err == noErr else { throw fail("设置音频渲染回调", err) }

        err = AudioUnitInitialize(au)
        guard err == noErr else { throw fail("初始化 HALOutput", err) }

        err = AudioOutputUnitStart(au)
        guard err == noErr else {
            AudioUnitUninitialize(au)
            throw fail("启动 HALOutput", err)
        }

        audioUnit = au
        currentDeviceID = verifyID
        deviceName = verifyName
        runningFlag = true
        ensureDeviceUnmutedAndFullVolume()

        NSLog("%@", "HAL 音频桥接已硬绑定 → \(verifyName) (deviceID=\(verifyID), isRunning=\(isRunning))")
    }

    func stop() {
        stopInternal(logStop: true)
    }

    private func stopInternal(logStop: Bool) {
        if let au = audioUnit {
            AudioOutputUnitStop(au)
            AudioUnitUninitialize(au)
            AudioComponentInstanceDispose(au)
            audioUnit = nil
        }
        runningFlag = false
        ring.clear()
        if logStop {
            NSLog("%@", "HAL 音频桥接已停止")
        }
    }

    func clearBuffer() {
        ring.clear()
    }

    func consumePulledCount() -> Int {
        ring.consumeStats().pulled
    }

    func consumeStats() -> (pulled: Int, trimmed: Int, bufferedMs: Double) {
        ring.consumeStats()
    }

    @discardableResult
    func feed(_ pcm: AVAudioPCMBuffer, gain: Float = 2.0) -> Float {
        guard let ch = pcm.floatChannelData?[0] else { return 0 }
        let frames = Int(pcm.frameLength)
        guard frames > 0 else { return 0 }
        return ring.push(UnsafeBufferPointer(start: ch, count: frames), gain: gain)
    }
}


/// 用系统自带的 Opus 解码（AudioToolbox），把设备的 160 字节帧解成 48 kHz 单声道 Float32。
final class MicrophoneDecoder {
    // One packet in flight on the platform thread. feed() copies the decoded
    // samples into the ring before the next packet can reuse these buffers.
    private let input: AVAudioCompressedBuffer
    private let output: AVAudioPCMBuffer
    private let converter: AVAudioConverter

    init() throws {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48000, mFormatID: kAudioFormatOpus, mFormatFlags: 0,
            mBytesPerPacket: 0, mFramesPerPacket: 960, mBytesPerFrame: 0,
            mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        guard let inFmt = AVAudioFormat(streamDescription: &asbd),
              let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: false),
              let conv = AVAudioConverter(from: inFmt, to: outFmt),
              let pcm = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: 960 * 2)
        else { throw NSError(domain: "BeanMic.Decoder", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法创建系统 Opus 解码器"]) }
        input = AVAudioCompressedBuffer(format: inFmt, packetCapacity: 1, maximumPacketSize: 160)
        output = pcm
        converter = conv
    }

    /// 解一帧（会去掉尾部补齐的 0）。
    func decode(_ frame: Data) throws -> AVAudioPCMBuffer {
        guard frame.count == 160 else { throw NSError(domain: "BeanMic.Decoder", code: 3) }
        let compressed = input
        let count = frame.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Int in
            var length = bytes.count
            while length > 1 && bytes[length - 1] == 0 { length -= 1 }
            compressed.data.copyMemory(from: bytes.baseAddress!, byteCount: length)
            return length
        }
        compressed.byteLength = UInt32(count)
        compressed.packetCount = 1
        compressed.packetDescriptions![0] = AudioStreamPacketDescription(
            mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(count))

        let out = output
        out.frameLength = 0
        var fed = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, outStatus in
            if fed { outStatus.pointee = .noDataNow; return nil }
            fed = true
            outStatus.pointee = .haveData
            return compressed
        }
        if status == .error { throw error ?? NSError(domain: "BeanMic.Decoder", code: 2) }
        return out
    }
}
