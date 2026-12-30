import SwiftUI
import AVFoundation

/// 单预览层独占绑定：仅当所在 Tab 处于激活态时连接 AVCaptureSession，避免双 Tab 共享会话抢占导致黑屏。
struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession
    var isActive: Bool = true

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.backgroundColor = .black
        view.previewLayer.videoGravity = .resizeAspectFill
        let targetSession: AVCaptureSession? = isActive ? session : nil
        if view.previewLayer.session !== targetSession {
            view.previewLayer.session = targetSession
        }
        view.applyPortraitRotation()
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {
        let targetSession: AVCaptureSession? = isActive ? session : nil
        if uiView.previewLayer.session !== targetSession {
            uiView.previewLayer.session = targetSession
        }
        uiView.applyPortraitRotation()
    }

    static func dismantleUIView(_ uiView: PreviewUIView, coordinator: ()) {
        uiView.previewLayer.session = nil
    }

    final class PreviewUIView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

        override func layoutSubviews() {
            super.layoutSubviews()
            previewLayer.frame = bounds
            applyPortraitRotation()
        }

        func applyPortraitRotation() {
            if let conn = previewLayer.connection, conn.isVideoRotationAngleSupported(90) {
                if conn.videoRotationAngle != 90 {
                    conn.videoRotationAngle = 90
                }
            }
        }
    }
}
