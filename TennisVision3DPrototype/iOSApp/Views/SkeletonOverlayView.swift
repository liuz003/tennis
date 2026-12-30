import SwiftUI

/// 将 Vision 3D 的 pointInImage 2D 投影实时叠加在相机画面上，方便现场确认全身入框与主侧识别。
struct SkeletonOverlayView: View {
    let joints2D: [String: Point2D]
    let handedness: Handedness
    let personSwitchWarning: Bool
    var framingStatus: FramingStatus = .noPerson
    var mirrorHorizontal: Bool = false

    private let bones: [(VisionJointKey, VisionJointKey)] = [
        (.topHead, .centerHead), (.centerHead, .centerShoulder),
        (.centerShoulder, .spine), (.spine, .root),
        (.centerShoulder, .leftShoulder), (.leftShoulder, .leftElbow), (.leftElbow, .leftWrist),
        (.centerShoulder, .rightShoulder), (.rightShoulder, .rightElbow), (.rightElbow, .rightWrist),
        (.root, .leftHip), (.leftHip, .leftKnee), (.leftKnee, .leftAnkle),
        (.root, .rightHip), (.rightHip, .rightKnee), (.rightKnee, .rightAnkle)
    ]

    var body: some View {
        Canvas { context, size in
            // 机位居中参考框（提示球员全身落在安全区内）
            let guideRect = CGRect(
                x: size.width * 0.14,
                y: size.height * 0.12,
                width: size.width * 0.72,
                height: size.height * 0.74
            )
            let borderColor: Color = {
                if personSwitchWarning { return .red.opacity(0.85) }
                switch framingStatus {
                case .optimal: return .green.opacity(0.85)
                case .tooFar, .tooClose: return .yellow.opacity(0.80)
                case .noPerson: return .white.opacity(0.28)
                }
            }()
            context.stroke(
                Path(roundedRect: guideRect, cornerRadius: 16),
                with: .color(borderColor),
                style: StrokeStyle(lineWidth: (personSwitchWarning || framingStatus == .optimal) ? 3 : 1.5, dash: [8, 6])
            )

            guard !joints2D.isEmpty else { return }

            func toScreen(_ pt: Point2D) -> CGPoint {
                let nx = mirrorHorizontal ? (1.0 - pt.x) : pt.x
                return CGPoint(x: CGFloat(nx) * size.width, y: CGFloat(1.0 - pt.y) * size.height)
            }

            // 绘制骨骼连线
            for (a, b) in bones {
                guard let pa = joints2D[a.rawValue], let pb = joints2D[b.rawValue] else { continue }
                var path = Path()
                path.move(to: toScreen(pa))
                path.addLine(to: toScreen(pb))

                let isDomArm = (handedness == .right && (a == .rightShoulder || a == .rightElbow)) ||
                               (handedness == .left && (a == .leftShoulder || a == .leftElbow))
                context.stroke(
                    path,
                    with: .color(isDomArm ? .yellow : .cyan.opacity(0.9)),
                    lineWidth: isDomArm ? 4 : 2.5
                )
            }

            // 绘制关节点
            for (name, pt) in joints2D {
                let p = toScreen(pt)
                let isWrist = (handedness == .right && name == VisionJointKey.rightWrist.rawValue) ||
                              (handedness == .left && name == VisionJointKey.leftWrist.rawValue)
                let r: CGFloat = isWrist ? 7 : 4.5
                let rect = CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)
                context.fill(Path(ellipseIn: rect), with: .color(isWrist ? .orange : .white))
            }
        }
        .allowsHitTesting(false)
    }
}
