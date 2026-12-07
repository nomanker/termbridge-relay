import AppKit
import CoreImage
import SwiftUI

/// Renders an in-memory, crisp QR code from a `termbridge://pair?...` string
/// using macOS built-in CoreImage (never written to disk or logged).
enum PairingQRCode {
    static func image(for content: String, dimension: CGFloat = 220) -> NSImage? {
        guard let data = content.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else {
            return nil
        }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }

        let scaleX = dimension / output.extent.size.width
        let scaleY = dimension / output.extent.size.height
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))

        let rep = NSCIImageRep(ciImage: scaled)
        let nsImage = NSImage(size: rep.size)
        nsImage.addRepresentation(rep)
        return nsImage
    }
}

struct PairingQRCodePanel: View {
    let pairingURI: String
    let onCopy: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text("手机扫码配对")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button {
                    onClose()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
            }

            if let qr = PairingQRCode.image(for: pairingURI, dimension: 200) {
                Image(nsImage: qr)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 196, height: 196)
                    .padding(12)
                    .background(Color.white)
                    .cornerRadius(12)
            } else {
                Text("无法生成配对二维码")
                    .font(.caption)
                    .foregroundColor(.red)
            }

            Text("用手机版 TermBridge Herdr →「扫码配对」直接扫描即可连接当前房间")
                .font(.caption2)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)

            Button {
                onCopy()
            } label: {
                Label("复制配对链接", systemImage: "doc.on.doc")
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.small)
        }
        .padding(12)
        .background(Color.primary.opacity(0.05))
        .cornerRadius(10)
    }
}
