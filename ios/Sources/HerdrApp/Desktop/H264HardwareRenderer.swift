import AVFoundation
import CoreMedia
import Foundation
import UIKit

/// Zero-copy hardware H.264 renderer backed by `AVSampleBufferDisplayLayer`.
/// Accepts Annex-B H.264 access units from macOS `DesktopStreamHelper`, extracts
/// SPS/PPS into a `CMVideoFormatDescription`, converts slice NALUs to 4-byte AVCC,
/// and displays each frame immediately on the GPU with minimal latency.
final class H264DisplayView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }

    var displayLayer: AVSampleBufferDisplayLayer {
        // swiftlint:disable:next force_cast
        layer as! AVSampleBufferDisplayLayer
    }

    var onFirstFrameRendered: (() -> Void)?
    var onNeedKeyframe: (() -> Void)?

    private let decodeQueue = DispatchQueue(label: "dev.termbridge.herdr.h264.decode", qos: .userInteractive)
    private var formatDesc: CMVideoFormatDescription?
    private var lastSps: Data?
    private var lastPps: Data?
    private var awaitingKeyframe = true
    private var firstFrameNotified = false
    private var frameCount: Int64 = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func reset() {
        decodeQueue.async { [weak self] in
            guard let self else { return }
            self.formatDesc = nil
            self.lastSps = nil
            self.lastPps = nil
            self.awaitingKeyframe = true
            self.firstFrameNotified = false
            self.frameCount = 0
            DispatchQueue.main.async {
                self.displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: false, completionHandler: nil)
            }
        }
    }

    func enqueueFrame(isKey: Bool, tsMs: UInt64, annexB: Data) {
        decodeQueue.async { [weak self] in
            self?.processFrame(isKey: isKey, tsMs: tsMs, annexB: annexB)
        }
    }

    private func processFrame(isKey: Bool, tsMs: UInt64, annexB: Data) {
        let nalus = DesktopH264Protocol.splitAnnexBNALUs(annexB)
        guard !nalus.isEmpty else { return }

        var newSps: Data?
        var newPps: Data?
        var sliceNalus: [Data] = []
        var hasIdr = isKey

        for nalu in nalus {
            guard let first = nalu.first else { continue }
            let nalType = first & 0x1F
            switch nalType {
            case 7:
                newSps = nalu
            case 8:
                newPps = nalu
            case 5:
                hasIdr = true
                sliceNalus.append(nalu)
            case 1:
                sliceNalus.append(nalu)
            default:
                // Skip AUD (9) / SEI (6) to keep sample buffers clean
                break
            }
        }

        if let sps = newSps, let pps = newPps {
            if sps != lastSps || pps != lastPps || formatDesc == nil {
                if let desc = createFormatDescription(sps: sps, pps: pps) {
                    formatDesc = desc
                    lastSps = sps
                    lastPps = pps
                }
            }
        }

        if awaitingKeyframe {
            guard hasIdr, formatDesc != nil else { return }
            awaitingKeyframe = false
        }

        guard let desc = formatDesc, !sliceNalus.isEmpty else { return }

        // Convert slice NALUs to 4-byte big-endian length-prefixed AVCC payload
        var avcc = Data()
        for nalu in sliceNalus {
            var bigLen = UInt32(nalu.count).bigEndian
            withUnsafeBytes(of: &bigLen) { avcc.append(contentsOf: $0) }
            avcc.append(nalu)
        }

        guard let sampleBuffer = createSampleBuffer(avcc: avcc, formatDesc: desc, tsMs: tsMs, isKey: hasIdr) else {
            return
        }

        frameCount += 1
        let shouldNotifyFirst = !firstFrameNotified
        if shouldNotifyFirst { firstFrameNotified = true }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let renderer = self.displayLayer.sampleBufferRenderer
            if renderer.status == .failed {
                AppDiagnostics.shared.warn("H264", "displayLayer failed: \(renderer.error?.localizedDescription ?? "unknown"), flushing")
                renderer.flush()
                self.decodeQueue.async {
                    self.awaitingKeyframe = true
                }
                self.onNeedKeyframe?()
                return
            }
            renderer.enqueue(sampleBuffer)
            if shouldNotifyFirst {
                AppDiagnostics.shared.info("H264", "first frame enqueued to hardware display layer")
                self.onFirstFrameRendered?()
            }
        }
    }

    private func createFormatDescription(sps: Data, pps: Data) -> CMVideoFormatDescription? {
        var desc: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBytes { spsRaw in
            pps.withUnsafeBytes { ppsRaw in
                guard let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return kCMFormatDescriptionError_InvalidParameter
                }
                let pointers: [UnsafePointer<UInt8>] = [spsPtr, ppsPtr]
                let sizes: [Int] = [sps.count, pps.count]
                return pointers.withUnsafeBufferPointer { ptrBuf in
                    sizes.withUnsafeBufferPointer { sizeBuf in
                        CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 2,
                            parameterSetPointers: ptrBuf.baseAddress!,
                            parameterSetSizes: sizeBuf.baseAddress!,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &desc
                        )
                    }
                }
            }
        }
        return status == noErr ? desc : nil
    }

    private func createSampleBuffer(
        avcc: Data,
        formatDesc: CMVideoFormatDescription,
        tsMs: UInt64,
        isKey: Bool
    ) -> CMSampleBuffer? {
        var blockBuffer: CMBlockBuffer?
        let len = avcc.count
        let allocStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: len,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: len,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard allocStatus == noErr, let block = blockBuffer else { return nil }

        let copyStatus = avcc.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: len
            )
        }
        guard copyStatus == noErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime.invalid,
            presentationTimeStamp: CMTime(value: Int64(tsMs), timescale: 1000),
            decodeTimeStamp: CMTime.invalid
        )
        var sampleSize = len
        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: formatDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sb = sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) as? [NSMutableDictionary],
           let dict = attachments.first {
            dict[kCMSampleAttachmentKey_DisplayImmediately] = kCFBooleanTrue
            if !isKey {
                dict[kCMSampleAttachmentKey_NotSync] = kCFBooleanTrue
            }
        }
        return sb
    }
}
