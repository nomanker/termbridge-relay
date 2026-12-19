import AVFoundation
import AudioToolbox
import Foundation

/// Captures local Mac microphone audio, resamples to 48 kHz mono Float32, applies a
/// gentle silence gate (~0 KB/s when not speaking), and hardware/AudioToolbox-encodes
/// 32 kbps AAC-LC frames for streaming back to the remote Mac (`CMD_MIC_AUDIO = 0x15`).
final class MacDesktopMicSender {
    private static let sampleRate: Double = 48_000
    private static let channels: UInt32 = 1
    private static let bitrateBps: UInt32 = 32_000
    private static let frameSamples: Int = 1024
    private static let silenceRmsThreshold: Float = 0.004
    private static let silenceHoldSec: TimeInterval = 0.45

    private let encodeQueue = DispatchQueue(label: "dev.termbridge.herdr.mac.mic.encode", qos: .userInteractive)
    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var resampler: AVAudioConverter?
    private var targetPcmFormat: AVAudioFormat?
    private var aacConverter: AudioConverterRef?
    private var pcmRing: [Float] = []
    private var lastVoiceAt: TimeInterval = 0
    private var running = false

    var onEncoded: ((_ tsMs: UInt64, _ aacData: Data) -> Void)?
    var onError: ((String) -> Void)?

    func start(completion: @escaping (Result<Void, Error>) -> Void) {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            startCaptureInternal(completion: completion)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                if granted {
                    self?.startCaptureInternal(completion: completion)
                } else {
                    let err = NSError(domain: "TetherMic", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: "未授予麦克风权限。请在「系统设置 → 隐私与安全性 → 麦克风」中勾选 Tether。",
                    ])
                    DispatchQueue.main.async { completion(.failure(err)) }
                }
            }
        case .denied, .restricted:
            let err = NSError(domain: "TetherMic", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "麦克风权限被拒绝。请在「系统设置 → 隐私与安全性 → 麦克风」中勾选 Tether。",
            ])
            DispatchQueue.main.async { completion(.failure(err)) }
        @unknown default:
            startCaptureInternal(completion: completion)
        }
    }

    func stop() {
        let engToStop: AVAudioEngine? = lock.withLock {
            running = false
            let e = engine
            engine = nil
            return e
        }
        if let eng = engToStop {
            eng.inputNode.removeTap(onBus: 0)
            eng.stop()
        }
        encodeQueue.async { [weak self] in
            guard let self else { return }
            self.pcmRing.removeAll(keepingCapacity: false)
            self.resampler = nil
            self.targetPcmFormat = nil
            if let conv = self.aacConverter {
                AudioConverterDispose(conv)
                self.aacConverter = nil
            }
        }
    }

    deinit {
        stop()
    }

    private func startCaptureInternal(completion: @escaping (Result<Void, Error>) -> Void) {
        encodeQueue.async { [weak self] in
            guard let self else { return }
            self.setupAacEncoderLocked()
            guard self.aacConverter != nil else {
                let err = NSError(domain: "TetherMic", code: 3, userInfo: [
                    NSLocalizedDescriptionKey: "无法初始化本机 AAC 麦克风编码器",
                ])
                DispatchQueue.main.async { completion(.failure(err)) }
                return
            }

            let eng = AVAudioEngine()
            let inputNode = eng.inputNode
            let inputFmt = inputNode.outputFormat(forBus: 0)
            guard inputFmt.sampleRate > 0 && inputFmt.channelCount > 0,
                  let targetFmt = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: Self.sampleRate,
                    channels: Self.channels,
                    interleaved: false
                  ),
                  let resamp = AVAudioConverter(from: inputFmt, to: targetFmt) else {
                let err = NSError(domain: "TetherMic", code: 4, userInfo: [
                    NSLocalizedDescriptionKey: "未检测到可用的本机麦克风输入设备",
                ])
                DispatchQueue.main.async { completion(.failure(err)) }
                return
            }

            self.targetPcmFormat = targetFmt
            self.resampler = resamp
            self.pcmRing.removeAll(keepingCapacity: true)
            self.lastVoiceAt = Date().timeIntervalSinceReferenceDate

            inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFmt) { [weak self] buffer, _ in
                self?.handleMicBuffer(buffer)
            }

            do {
                eng.prepare()
                try eng.start()
                self.lock.withLock {
                    self.engine = eng
                    self.running = true
                }
                DispatchQueue.main.async { completion(.success(())) }
            } catch {
                inputNode.removeTap(onBus: 0)
                let err = NSError(domain: "TetherMic", code: 5, userInfo: [
                    NSLocalizedDescriptionKey: "启动麦克风采集失败：\(error.localizedDescription)",
                ])
                DispatchQueue.main.async { completion(.failure(err)) }
            }
        }
    }

    private func setupAacEncoderLocked() {
        if let existing = aacConverter {
            AudioConverterDispose(existing)
            aacConverter = nil
        }

        var inDesc = AudioStreamBasicDescription(
            mSampleRate: Self.sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4 * Self.channels,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4 * Self.channels,
            mChannelsPerFrame: Self.channels,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var outDesc = AudioStreamBasicDescription(
            mSampleRate: Self.sampleRate,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(Self.frameSamples),
            mBytesPerFrame: 0,
            mChannelsPerFrame: Self.channels,
            mBitsPerChannel: 0,
            mReserved: 0
        )
        var conv: AudioConverterRef?
        guard AudioConverterNew(&inDesc, &outDesc, &conv) == noErr, let created = conv else {
            return
        }
        var br = Self.bitrateBps
        AudioConverterSetProperty(created, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &br)
        var quality = UInt32(kAudioConverterQuality_Medium)
        AudioConverterSetProperty(created, kAudioConverterCodecQuality, UInt32(MemoryLayout<UInt32>.size), &quality)
        self.aacConverter = created
    }

    private func handleMicBuffer(_ buffer: AVAudioPCMBuffer) {
        guard lock.withLock({ running }) else { return }
        guard buffer.frameLength > 0 else { return }

        // Copy input buffer immediately so tap thread returns without stalling CoreAudio
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { return }
        copy.frameLength = buffer.frameLength
        if let srcData = buffer.floatChannelData, let dstData = copy.floatChannelData {
            let chCount = Int(buffer.format.channelCount)
            let bytes = Int(buffer.frameLength) * MemoryLayout<Float>.size
            for c in 0..<chCount {
                memcpy(dstData[c], srcData[c], bytes)
            }
        }

        encodeQueue.async { [weak self] in
            self?.processResampledBufferLocked(copy)
        }
    }

    private func processResampledBufferLocked(_ inBuf: AVAudioPCMBuffer) {
        guard lock.withLock({ running }),
              let resamp = resampler,
              let targetFmt = targetPcmFormat else { return }

        let ratio = targetFmt.sampleRate / max(1.0, inBuf.format.sampleRate)
        let outCap = AVAudioFrameCount(max(64, Int(ceil(Double(inBuf.frameLength) * ratio)) + 32))
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFmt, frameCapacity: outCap) else { return }

        var supplied = false
        var err: NSError?
        let status = resamp.convert(to: outBuf, error: &err) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return inBuf
        }
        guard status != .error, err == nil, outBuf.frameLength > 0,
              let ch0 = outBuf.floatChannelData?[0] else { return }

        let count = Int(outBuf.frameLength)
        pcmRing.append(contentsOf: UnsafeBufferPointer(start: ch0, count: count))
        if pcmRing.count > Self.frameSamples * 12 {
            pcmRing.removeFirst(pcmRing.count - Self.frameSamples * 4)
        }

        while pcmRing.count >= Self.frameSamples {
            let frame = Array(pcmRing.prefix(Self.frameSamples))
            pcmRing.removeFirst(Self.frameSamples)

            var sumSq: Float = 0
            for s in frame { sumSq += s * s }
            let rms = sqrt(sumSq / Float(Self.frameSamples))
            let now = Date().timeIntervalSinceReferenceDate
            if rms >= Self.silenceRmsThreshold {
                lastVoiceAt = now
            } else if now - lastVoiceAt > Self.silenceHoldSec {
                continue
            }

            if let aac = encodeFrameLocked(frame), !aac.isEmpty {
                let tsMs = UInt64(Date().timeIntervalSince1970 * 1000.0)
                onEncoded?(tsMs, aac)
            }
        }
    }

    private final class EncoderInputBox {
        let ptr: UnsafeMutableRawPointer
        let count: Int
        var consumed = false
        init(ptr: UnsafeMutableRawPointer, count: Int) {
            self.ptr = ptr
            self.count = count
        }
    }

    private func encodeFrameLocked(_ samples: [Float]) -> Data? {
        guard let conv = aacConverter else { return nil }
        var localSamples = samples
        let maxOut = 2048
        var outBytes = [UInt8](repeating: 0, count: maxOut)
        var pktCount: UInt32 = 1
        var pktDesc = AudioStreamPacketDescription()

        let status: OSStatus = localSamples.withUnsafeMutableBytes { inRaw in
            guard let inBase = inRaw.baseAddress else { return -50 }
            let box = EncoderInputBox(ptr: inBase, count: samples.count)
            return outBytes.withUnsafeMutableBytes { outRaw in
                var outList = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: Self.channels,
                        mDataByteSize: UInt32(maxOut),
                        mData: outRaw.baseAddress
                    )
                )
                let userData = Unmanaged.passUnretained(box).toOpaque()
                return AudioConverterFillComplexBuffer(
                    conv,
                    { _, ioNumberDataPackets, ioData, _, inUserData in
                        guard let ptr = inUserData else {
                            ioNumberDataPackets.pointee = 0
                            return -50
                        }
                        let b = Unmanaged<EncoderInputBox>.fromOpaque(ptr).takeUnretainedValue()
                        if b.consumed {
                            // Non-zero sentinel tells AudioConverter "no more data right now"
                            // (returning noErr with 0 packets would permanently signal EOF!).
                            ioNumberDataPackets.pointee = 0
                            return 100
                        }
                        b.consumed = true
                        let count = min(Int(ioNumberDataPackets.pointee), b.count)
                        ioNumberDataPackets.pointee = UInt32(count)
                        let abl = UnsafeMutableAudioBufferListPointer(ioData)
                        abl[0].mNumberChannels = MacDesktopMicSender.channels
                        abl[0].mDataByteSize = UInt32(count * MemoryLayout<Float>.size)
                        abl[0].mData = b.ptr
                        return noErr
                    },
                    userData,
                    &pktCount,
                    &outList,
                    &pktDesc
                )
            }
        }

        guard (status == noErr || status == 100), pktCount == 1, pktDesc.mDataByteSize > 0 else { return nil }
        let start = Int(pktDesc.mStartOffset)
        let len = Int(pktDesc.mDataByteSize)
        guard start >= 0 && start + len <= maxOut else { return nil }
        return Data(outBytes[start..<(start + len)])
    }
}
