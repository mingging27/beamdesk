import SwiftUI
import UIKit
import AVFoundation
import BeamCore

/// Scans the QR code that BeamDesk shows on the Mac.
public struct QRScannerView: View {
    @Environment(\.dismiss) private var dismiss
    let onScanned: (PairingPayload) -> Void
    @State private var errorMessage: String?

    public var body: some View {
        NavigationStack {
            ZStack {
                QRCameraPreview { code in
                    guard let payload = PairingPayload.fromURI(code) else {
                        errorMessage = "올바른 BeamDesk QR 코드가 아닙니다."
                        return false
                    }
                    onScanned(payload)
                    dismiss()
                    return true
                }
                .ignoresSafeArea()

                // Sleek viewfinder overlay
                VStack(spacing: 20) {
                    Spacer()
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .strokeBorder(.white.opacity(0.9), lineWidth: 3)
                        .frame(width: 260, height: 260)
                        .background(Color.black.opacity(0.05))
                    Text(errorMessage ?? "맥북 BeamDesk Host 화면의 QR 코드를 비춰주세요")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                        .foregroundStyle(.white)
                    Spacer()
                }
            }
            .navigationTitle("QR 코드 페어링")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("닫기") { dismiss() }
                }
            }
        }
    }
}

private struct QRCameraPreview: UIViewControllerRepresentable {
    /// Returns `true` for the code that was wanted, which ends the scan.
    let accept: (String) -> Bool

    func makeUIViewController(context: Context) -> QRScannerViewController {
        QRScannerViewController(accept: accept)
    }

    func updateUIViewController(_ uiViewController: QRScannerViewController, context: Context) {}
}

private final class QRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    private let accept: (String) -> Bool
    private let captureSession = AVCaptureSession()
    /// Starting and stopping the camera takes a moment, so neither happens on the main queue.
    private let cameraQueue = DispatchQueue(label: "com.beamdesk.ipad.qrcamera")
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var isDone = false
    /// The camera reports the same code many times a second.
    private var lastRejected: String?

    init(accept: @escaping (String) -> Bool) {
        self.accept = accept
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              captureSession.canAddInput(input) else {
            return
        }
        captureSession.addInput(input)

        let output = AVCaptureMetadataOutput()
        if captureSession.canAddOutput(output) {
            captureSession.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
        }

        let layer = AVCaptureVideoPreviewLayer(session: captureSession)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        self.previewLayer = layer

        cameraQueue.async { [captureSession] in captureSession.startRunning() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopCamera()
    }

    private func stopCamera() {
        cameraQueue.async { [captureSession] in captureSession.stopRunning() }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
        guard !isDone,
              let code = (metadataObjects.first as? AVMetadataMachineReadableCodeObject)?.stringValue,
              code != lastRejected else {
            return
        }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        if accept(code) {
            isDone = true
            stopCamera()
        } else {
            lastRejected = code
        }
    }
}
