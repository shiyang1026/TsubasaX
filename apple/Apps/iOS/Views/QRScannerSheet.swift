@preconcurrency import AVFoundation
import SwiftUI
import UIKit

struct QRScannerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    let onScanned: @MainActor (String) -> Void

    @State private var authorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var torchEnabled = false
    @State private var scanError: String?

    var body: some View {
        NavigationStack {
            Group {
                if !isCameraAvailable {
                    ContentUnavailableView(
                        "当前设备无可用相机",
                        systemImage: "camera.metering.unknown",
                        description: Text("请改用粘贴链接或导入订阅链接")
                    )
                } else if authorizationStatus == .authorized {
                    ZStack {
                        QRCameraPreview(
                            torchEnabled: torchEnabled,
                            onScanned: { payload in
                                onScanned(payload)
                                dismiss()
                            },
                            onError: { message in
                                scanError = message
                            }
                        )
                        .ignoresSafeArea()

                        scannerOverlay
                    }
                } else if authorizationStatus == .notDetermined {
                    ProgressView("正在请求相机权限…")
                        .task {
                            let granted = await AVCaptureDevice.requestAccess(for: .video)
                            authorizationStatus = granted ? .authorized : .denied
                        }
                } else {
                    ContentUnavailableView {
                        Label("未开启相机权限", systemImage: "camera.fill")
                    } description: {
                        Text("请在系统设置中允许 TsubasaX 访问相机以扫描二维码。")
                    } actions: {
                        Button("打开系统设置") {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                openURL(url)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
            .navigationTitle("扫描二维码")
            .navigationBarTitleDisplayMode(.inline)
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    authorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                if authorizationStatus == .authorized, isTorchAvailable {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            torchEnabled.toggle()
                        } label: {
                            Image(systemName: torchEnabled ? "flashlight.on.fill" : "flashlight.off.fill")
                        }
                        .accessibilityLabel(torchEnabled ? "关闭手电筒" : "开启手电筒")
                    }
                }
            }
        }
    }

    private var isCameraAvailable: Bool {
        AVCaptureDevice.default(for: .video) != nil
    }

    private var isTorchAvailable: Bool {
        AVCaptureDevice.default(for: .video)?.hasTorch == true
    }

    private var scannerOverlay: some View {
        VStack(spacing: 16) {
            Spacer()
            RoundedRectangle(cornerRadius: 20)
                .strokeBorder(.white.opacity(0.9), lineWidth: 2.5)
                .frame(width: 240, height: 240)
                .shadow(color: .black.opacity(0.45), radius: 12)
            Text(scanError ?? "将节点或订阅二维码置于框内")
                .font(.footnote.weight(.medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.black.opacity(0.55), in: Capsule())
            Spacer()
        }
        .padding()
    }
}

private struct QRCameraPreview: UIViewControllerRepresentable {
    let torchEnabled: Bool
    let onScanned: @MainActor (String) -> Void
    let onError: @MainActor (String) -> Void

    func makeUIViewController(context _: Context) -> QRCameraViewController {
        let controller = QRCameraViewController()
        controller.onScanned = onScanned
        controller.onError = onError
        return controller
    }

    func updateUIViewController(_ uiViewController: QRCameraViewController, context _: Context) {
        uiViewController.onScanned = onScanned
        uiViewController.onError = onError
        uiViewController.setTorch(enabled: torchEnabled)
    }
}

private final class CaptureSessionController: @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "io.github.shiyang1026.tsubasax.qr-session")
    private var isConfigured = false

    func configureAndStart(
        delegate: any AVCaptureMetadataOutputObjectsDelegate & Sendable,
        onReady: @escaping @MainActor () -> Void,
        onError: @escaping @MainActor (String) -> Void
    ) {
        queue.async { [self] in
            guard let device = AVCaptureDevice.default(for: .video) else {
                Task { @MainActor in onError("未检测到可用摄像头") }
                return
            }
            do {
                session.beginConfiguration()
                let input = try AVCaptureDeviceInput(device: device)
                let output = AVCaptureMetadataOutput()
                guard session.canAddInput(input), session.canAddOutput(output) else {
                    session.commitConfiguration()
                    Task { @MainActor in onError("无法初始化摄像头会话") }
                    return
                }
                session.addInput(input)
                session.addOutput(output)
                output.setMetadataObjectsDelegate(delegate, queue: .main)
                output.metadataObjectTypes = [.qr]
                session.commitConfiguration()
                isConfigured = true
                Task { @MainActor in onReady() }
                session.startRunning()
            } catch {
                session.commitConfiguration()
                let message = "摄像头启动失败：\(error.localizedDescription)"
                Task { @MainActor in onError(message) }
            }
        }
    }

    func resumeIfNeeded() {
        queue.async { [self] in
            if isConfigured, !session.isRunning {
                session.startRunning()
            }
        }
    }

    func stop() {
        queue.async { [self] in
            if session.isRunning {
                session.stopRunning()
            }
        }
    }

    func setTorch(enabled: Bool) {
        queue.async {
            guard let device = AVCaptureDevice.default(for: .video), device.hasTorch else { return }
            let targetMode: AVCaptureDevice.TorchMode = enabled ? .on : .off
            guard device.torchMode != targetMode else { return }
            do {
                try device.lockForConfiguration()
                device.torchMode = targetMode
                device.unlockForConfiguration()
            } catch {
                // Torch toggle failures are non-fatal.
            }
        }
    }
}

@MainActor
private final class QRCameraViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onScanned: (@MainActor (String) -> Void)?
    var onError: (@MainActor (String) -> Void)?

    private let controller = CaptureSessionController()
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var didDeliverResult = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        let layer = AVCaptureVideoPreviewLayer(session: controller.session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        previewLayer = layer

        controller.configureAndStart(
            delegate: self,
            onReady: { [weak self] in
                self?.updatePreviewRotation()
            },
            onError: { [weak self] message in
                self?.onError?(message)
            }
        )
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
        updatePreviewRotation()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if !didDeliverResult {
            controller.resumeIfNeeded()
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        controller.setTorch(enabled: false)
        controller.stop()
    }

    func setTorch(enabled: Bool) {
        controller.setTorch(enabled: enabled)
    }

    private func updatePreviewRotation() {
        guard let connection = previewLayer?.connection,
              let orientation = view.window?.windowScene?.interfaceOrientation
        else {
            return
        }
        let angle: CGFloat = switch orientation {
        case .portrait:
            90
        case .portraitUpsideDown:
            270
        case .landscapeLeft:
            180
        case .landscapeRight:
            0
        default:
            90
        }
        if connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
    }

    nonisolated func metadataOutput(
        _: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from _: AVCaptureConnection
    ) {
        guard let readable = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let value = readable.stringValue,
              !value.isEmpty
        else {
            return
        }
        Task { @MainActor [weak self] in
            guard let self, !didDeliverResult else { return }
            didDeliverResult = true
            controller.setTorch(enabled: false)
            controller.stop()
            onScanned?(value)
        }
    }
}
