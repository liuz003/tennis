import SwiftUI
import AVFoundation

/// v2.6 全局常驻唯一相机预览层：只在首次创建时绑定一次 AVCaptureSession，
/// 彻底消除 Tab 切换时反复拆卸/重建预览层导致的主线程卡顿。
struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.backgroundColor = .black
        view.previewLayer.videoGravity = .resizeAspectFill
        view.previewLayer.session = session
        view.applyPortraitRotation()
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {
        uiView.applyPortraitRotation()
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
