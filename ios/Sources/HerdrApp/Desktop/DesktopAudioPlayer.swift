import AVFoundation
import AudioToolbox
import Foundation

/// Low-latency native iOS AAC-LC audio player for remote desktop audio (`MSG_AUDIO = 0x06`).
final class DesktopAudioPlayer {
    private let queue = DispatchQueue(label: "dev.termbridge.herdr.ios.audio", qos: .userInteractive)
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()

    private var compressedFormat: AVAudioFormat?
    private var pcmFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var sampleRate: Double = 48_000
    private var channels: UInt32 = 1
    private var started = false
    private var pendingBuffers = 0
    private let maxPendingBuffers = 6

    func start(sampleRate: Int = 48_000, channels: Int = 1) {
        queue.async { [weak self] in
            self?.configureLocked(
                sampleRate: Double(max(8000, sampleRate)),
                channels: UInt32(max(1, min(2, channels)))
            )
        }
    }

    func enqueue(aacData: Data) {
        guard !aacData.isEmpty else { return }
        queue.async { [weak self] in
            self?.decodeAndPlayLocked(aacData)
        }
    }

    func stop() {
        queue.sync {
            self.stopLocked()
        }
    }

    deinit {
        stopLocked()
    }

    private func configureLocked(sampleRate: Double, channels: UInt32) {
        if started && self.sampleRate == sampleRate && self.channels == channels {
            if !engine.isRunning {
                try? engine.start()
            }
            if !playerNode.isPlaying {
                playerNode.play()
            }
            return
        }

        stopLocked()
        self.sampleRate = sampleRate
        self.channels = channels

        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setPreferredSampleRate(sampleRate)
        try? session.setPreferredIOBufferDuration(0.02)
        try? session.setActive(true)

        var inDesc = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 0,
            mReserved: 0
        )
        guard let inFmt = AVAudioFormat(streamDescription: &inDesc),
              let outFmt = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: channels,
                interleaved: false
              ),
              let conv = AVAudioConverter(from: inFmt, to: outFmt) else {
            return
        }

        if engine.attachedNodes.contains(playerNode) {
            engine.detach(playerNode)
        }
        engine.attach(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: outFmt)

        do {
            try engine.start()
            playerNode.play()
            self.compressedFormat = inFmt
            self.pcmFormat = outFmt
            self.converter = conv
            self.pendingBuffers = 0
            self.started = true
        } catch {
            stopLocked()
        }
    }

    private func decodeAndPlayLocked(_ aacData: Data) {
        if !started {
            configureLocked(sampleRate: sampleRate, channels: channels)
        }
        guard started,
              let inFmt = compressedFormat,
              let outFmt = pcmFormat,
              let conv = converter else { return }

        if pendingBuffers >= maxPendingBuffers {
            return
        }

        let inBuf = AVAudioCompressedBuffer(
            format: inFmt,
            packetCapacity: 1,
            maximumPacketSize: max(aacData.count, 1024)
        )
        inBuf.packetCount = 1
        inBuf.byteLength = UInt32(aacData.count)
        aacData.copyBytes(to: inBuf.data.assumingMemoryBound(to: UInt8.self), count: aacData.count)
        if let descs = inBuf.packetDescriptions {
            descs[0].mStartOffset = 0
            descs[0].mVariableFramesInPacket = 0
            descs[0].mDataByteSize = UInt32(aacData.count)
        }

        guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: 1024) else { return }
        var supplied = false
        var err: NSError?
        let status = conv.convert(to: outBuf, error: &err) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return inBuf
        }

        guard status != .error, err == nil, outBuf.frameLength > 0 else { return }

        if !engine.isRunning {
            try? engine.start()
        }
        if !playerNode.isPlaying {
            playerNode.play()
        }

        pendingBuffers += 1
        playerNode.scheduleBuffer(outBuf) { [weak self] in
            self?.queue.async {
                if let self, self.pendingBuffers > 0 {
                    self.pendingBuffers -= 1
                }
            }
        }
    }

    private func stopLocked() {
        started = false
        pendingBuffers = 0
        playerNode.stop()
        if engine.isRunning {
            engine.stop()
        }
        if engine.attachedNodes.contains(playerNode) {
            engine.disconnectNodeOutput(playerNode)
            engine.detach(playerNode)
        }
        converter = nil
        compressedFormat = nil
        pcmFormat = nil
    }
}
