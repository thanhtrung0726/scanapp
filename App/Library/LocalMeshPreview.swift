import SwiftUI
import UIKit
import simd

struct LocalMeshPreview: UIViewRepresentable {
    let mesh: MeshData
    func makeUIView(context: Context) -> LocalMeshCanvas { LocalMeshCanvas(mesh: mesh) }
    func updateUIView(_ view: LocalMeshCanvas, context: Context) {}
    static func dismantleUIView(_ view: LocalMeshCanvas, coordinator: ()) { view.stop() }
}

final class LocalMeshCanvas: UIView {
    private let picture = UIImageView()
    private let hint = UILabel()
    private let worker = DispatchQueue(label: "scan3d.local.raster", qos: .userInitiated)
    private var model: LocalRaster?
    private var orientation = simd_quatf(angle: 0, axis: SIMD3<Float>(0,1,0))
    private var zoom: Float = 1
    private var offset = SIMD2<Float>.zero
    private var lastSize = CGSize.zero
    private var busy = false
    private var dirty = false
    private var interactive = false
    private var stopped = false

    init(mesh: MeshData) {
        super.init(frame: .zero)
        backgroundColor = studioBGColor
        clipsToBounds = true
        picture.contentMode = .scaleAspectFit
        addSubview(picture)
        hint.text = "Đang dựng mô hình…"
        hint.font = .preferredFont(forTextStyle: .callout)
        hint.textColor = .white
        hint.numberOfLines = 0
        hint.textAlignment = .center
        addSubview(hint)
        let reset = UIButton(type: .system)
        reset.setImage(UIImage(systemName: "scope"), for: .normal)
        reset.tintColor = .white
        reset.accessibilityLabel = "Đặt lại góc nhìn"
        reset.addTarget(self, action: #selector(resetCamera), for: .touchUpInside)
        addSubview(reset)
        reset.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            reset.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            reset.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            reset.widthAnchor.constraint(equalToConstant: 44),
            reset.heightAnchor.constraint(equalToConstant: 44)
        ])
        let rotate = UIPanGestureRecognizer(target: self, action: #selector(drag(_:)))
        rotate.maximumNumberOfTouches = 1
        addGestureRecognizer(rotate)
        let move = UIPanGestureRecognizer(target: self, action: #selector(drag(_:)))
        move.minimumNumberOfTouches = 2
        addGestureRecognizer(move)
        addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinch(_:))))
        let tap = UITapGestureRecognizer(target: self, action: #selector(resetCamera))
        tap.numberOfTapsRequired = 2
        addGestureRecognizer(tap)
        worker.async { [weak self] in
            let raster = LocalRaster(mesh)
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.stopped else { return }
                self.model = raster
                if raster == nil { self.hint.text = "Mesh không có mặt hợp lệ" }
                self.redraw()
            }
        }
    }

    required init?(coder: NSCoder) { return nil }

    func stop() {
        stopped = true
        model = nil
        picture.image = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        picture.frame = bounds
        hint.frame = bounds.insetBy(dx: 18, dy: 8)
        if lastSize != bounds.size {
            lastSize = bounds.size
            redraw()
        }
    }

    @objc private func resetCamera() {
        zoom = 1
        offset = .zero
        orientation = simd_quatf(angle: 0, axis: SIMD3<Float>(0,1,0))
        interactive = false
        redraw()
    }

    @objc private func drag(_ gesture: UIPanGestureRecognizer) {
        let shift = gesture.translation(in: self)
        gesture.setTranslation(.zero, in: self)
        let dx = Float(shift.x / max(1,bounds.width))
        let dy = Float(shift.y / max(1,bounds.height))
        if gesture.minimumNumberOfTouches == 2 {
            offset.x = max(-0.45, min(0.45, offset.x + dx))
            offset.y = max(-0.45, min(0.45, offset.y + dy))
        } else {
            let pitch = simd_quatf(angle: dy * .pi, axis: SIMD3<Float>(1,0,0))
            let yaw = simd_quatf(angle: -dx * .pi, axis: SIMD3<Float>(0,1,0))
            orientation = simd_normalize(pitch * yaw * orientation)
        }
        interactive = gesture.state == .changed
        redraw()
    }

    @objc private func pinch(_ gesture: UIPinchGestureRecognizer) {
        zoom = min(8, max(0.3, zoom * Float(gesture.scale)))
        gesture.scale = 1
        interactive = gesture.state == .changed
        redraw()
    }

    // Keep at most one render in flight and coalesce touch updates to the newest pose.
    private func redraw() {
        guard !stopped, let model, bounds.width > 2, bounds.height > 2 else { return }
        guard !busy else { dirty = true; return }
        busy = true
        dirty = false
        let factor = min(3, (interactive ? 520 : 1280) / max(bounds.width,bounds.height))
        let width = max(1,Int(bounds.width * factor))
        let height = max(1,Int(bounds.height * factor))
        let pose = orientation, magnification = zoom, pan = offset
        worker.async { [weak self] in
            let bytes = model.render(width: width, height: height, rotation: pose, zoom: magnification, pan: pan)
            var image: CGImage?
            if let bytes, let provider = CGDataProvider(data: Data(bytes) as CFData) {
                image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                    bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                    provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
            }
            let frame = image
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.stopped else { return }
                self.busy = false
                if let frame {
                    self.picture.image = UIImage(cgImage: frame)
                    self.hint.isHidden = true
                } else {
                    self.picture.image = nil
                    self.hint.isHidden = false
                    self.hint.text = "Không thấy mặt lưới ở góc này. Vuốt để xoay hoặc chạm hai lần để đặt lại."
                }
                if self.dirty { self.redraw() }
            }
        }
    }
}
