import SwiftUI
@preconcurrency import AVFoundation

public struct AGCameraPreviewView: UIViewRepresentable {
    public let session: AVCaptureSession
    public let onTapFocus: (CGPoint, CGPoint) -> Void

    public init(session: AVCaptureSession, onTapFocus: @escaping (CGPoint, CGPoint) -> Void) {
        self.session = session
        self.onTapFocus = onTapFocus
    }

    public func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.videoPreviewLayer.session = session
        view.videoPreviewLayer.videoGravity = .resizeAspectFill
        view.onTap = onTapFocus
        return view
    }

    public func updateUIView(_ uiView: PreviewUIView, context: Context) {
        if uiView.videoPreviewLayer.session !== session {
            uiView.videoPreviewLayer.session = session
        }
    }

    public final class PreviewUIView: UIView {
        public override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        public var videoPreviewLayer: AVCaptureVideoPreviewLayer {
            layer as! AVCaptureVideoPreviewLayer
        }
        public var onTap: ((CGPoint, CGPoint) -> Void)?

        public override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
            addGestureRecognizer(tap)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
            let viewPt = gesture.location(in: self)
            let devicePt = videoPreviewLayer.captureDevicePointConverted(fromLayerPoint: viewPt)
            onTap?(devicePt, viewPt)
        }
    }
}
