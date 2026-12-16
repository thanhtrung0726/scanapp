import SwiftUI
import AVFoundation
import SceneKit
import simd

@main
struct Scan3DApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

struct ContentView: View {
    @StateObject private var s = Scanner()
    var body: some View {
        VStack(spacing: 8) {
            SceneView(scene: s.scene, pointOfView: s.eye, options: [.allowsCameraControl])
            Text(s.status).font(.footnote).monospacedDigit()
            slider("Gần", $s.near, 150...500)
            slider("Xa", $s.far, 200...800)
            slider("Rộng", $s.radius, 30...250)
            HStack(spacing: 20) {
                Button(s.scanning ? "Dừng" : "Quét") { s.toggle() }.buttonStyle(.borderedProminent)
                Button("Xóa") { s.reset() }
                Menu("Xuất") {
                    ForEach(Format.allCases, id: \.self) { f in Button(f.rawValue) { s.export(f) } }
                }
            }
            if let url = s.file { ShareLink("Gửi \(url.lastPathComponent)", item: url) }
        }
        .padding(.bottom)
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true; s.start() }
    }
    func slider(_ name: String, _ v: Binding<Float>, _ r: ClosedRange<Float>) -> some View {
        HStack {
            Text("\(name) \(Int(v.wrappedValue)) mm").font(.caption).frame(width: 100, alignment: .leading)
            Slider(value: v, in: r)
        }.padding(.horizontal)
    }
}

enum Format: String, CaseIterable {
    case plyBinary = "PLY nhị phân", plyText = "PLY chữ", xyz = "XYZ", asc = "ASC", obj = "OBJ (điểm)"
}

struct Voxel { var p = SIMD3<Float>(), n = SIMD3<Float>(); var c: Float = 0 }
struct Sample { var p: SIMD3<Float>; var n: SIMD3<Float> }

final class Scanner: NSObject, ObservableObject, AVCaptureDepthDataOutputDelegate {
    @Published var near: Float = 200
    @Published var far: Float = 450
    @Published var radius: Float = 120
    @Published var status = "Đang mở camera..."
    @Published var scanning = false
    @Published var file: URL?

    let scene = SCNScene()
    let eye = SCNNode()
    private let liveNode = SCNNode(), modelNode = SCNNode()
    private let session = AVCaptureSession()
    private let output = AVCaptureDepthDataOutput()
    private let queue = DispatchQueue(label: "scan")

    private var model: [SIMD3<Int32>: Voxel] = [:]
    private var pose = matrix_identity_float4x4
    private var recording = false
    private var frame = 0

    override init() {
        super.init()
        scene.background.contents = UIColor.black
        eye.camera = SCNCamera()
        eye.camera?.zNear = 0.01
        eye.position = SCNVector3(0, 0, 0.1)
        scene.rootNode.addChildNode(eye)
        let root = SCNNode()
        root.eulerAngles.z = -.pi / 2
        root.addChildNode(liveNode)
        root.addChildNode(modelNode)
        scene.rootNode.addChildNode(root)
    }

    func start() {
        AVCaptureDevice.requestAccess(for: .video) { ok in
            if ok { self.queue.async { self.setup() } }
        }
    }

    private func setup() {
        if session.isRunning { return }
        guard let dev = AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front),
              let input = try? AVCaptureDeviceInput(device: dev) else { return }
        session.beginConfiguration()
        session.sessionPreset = .vga640x480
        session.addInput(input)
        session.addOutput(output)
        output.isFilteringEnabled = false
        output.alwaysDiscardsLateDepthData = true
        output.setDelegate(self, callbackQueue: queue)
        let best = dev.activeFormat.supportedDepthDataFormats
            .filter { CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_DepthFloat32 }
            .max { CMVideoFormatDescriptionGetDimensions($0.formatDescription).width
                 < CMVideoFormatDescriptionGetDimensions($1.formatDescription).width }
        if let best = best, (try? dev.lockForConfiguration()) != nil {
            dev.activeDepthDataFormat = best
            dev.unlockForConfiguration()
        }
        session.commitConfiguration()
        session.startRunning()
    }

    func toggle() {
        scanning.toggle()
        let on = scanning
        queue.async {
            self.recording = on
            if !on { self.file = nil; self.write(.plyBinary, name: "goc") }
        }
    }

    func reset() {
        queue.async {
            self.model = [:]
            self.pose = matrix_identity_float4x4
            DispatchQueue.main.async { self.modelNode.geometry = nil; self.file = nil }
        }
    }

    func export(_ f: Format) { queue.async { self.write(f, name: "scan") } }

    func depthDataOutput(_ o: AVCaptureDepthDataOutput, didOutput depthData: AVDepthData,
                         timestamp: CMTime, connection: AVCaptureConnection) {
        frame += 1
        let data = depthData.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        guard let cal = data.cameraCalibrationData else { return }
        let map = data.depthDataMap
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(map) else { return }
        let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map)
        let row = CVPixelBufferGetBytesPerRow(map)
        let k = cal.intrinsicMatrix
        let s = Float(w) / Float(cal.intrinsicMatrixReferenceDimensions.width)
        let fx = k[0][0] * s, fy = k[1][1] * s, cx = k[2][0] * s, cy = k[2][1] * s
        let (lo, hi, rad) = (near / 1000, far / 1000, radius / 1000)

        func depth(_ x: Int, _ y: Int) -> Float {
            base.advanced(by: y * row).assumingMemoryBound(to: Float32.self)[x]
        }
        func point(_ x: Int, _ y: Int, _ z: Float) -> SIMD3<Float> {
            SIMD3((Float(x) - cx) * z / fx, (Float(y) - cy) * z / fy, z)
        }

        var samples: [Sample] = []
        for y in stride(from: 2, to: h - 2, by: 2) {
            for x in stride(from: 2, to: w - 2, by: 2) {
                let z = depth(x, y)
                guard z > lo, z < hi else { continue }
                let p = point(x, y, z)
                guard abs(p.x) < rad, abs(p.y) < rad else { continue }
                let a = depth(x - 2, y), b = depth(x + 2, y), c = depth(x, y - 2), d = depth(x, y + 2)
                guard abs(a - z) < 0.005, abs(b - z) < 0.005, abs(c - z) < 0.005, abs(d - z) < 0.005 else { continue }
                var n = simd_normalize(simd_cross(point(x + 2, y, b) - point(x - 2, y, a),
                                                  point(x, y + 2, d) - point(x, y - 2, c)))
                if simd_dot(n, p) > 0 { n = -n }
                if -simd_dot(n, simd_normalize(p)) > 0.34 { samples.append(Sample(p: p, n: n)) }
            }
        }

        var message = "Xem trước: \(samples.count) điểm"
        if recording && samples.count > 300 {
            if model.isEmpty || align(samples, fx: fx, fy: fy, cx: cx, cy: cy, w: w, h: h) {
                fuse(samples)
                message = "Đang quét: \(model.count) điểm"
            } else {
                message = "MẤT BÁM - xoay ngược lại một chút"
            }
        }
        if frame % 3 == 0 {
            let live = recording ? [] : samples.map { flip($0.p) - SIMD3(0, 0, -(lo + hi) / 2) }
            let shown = model.values.filter { $0.c >= 2 }.map { flip($0.p / $0.c) - SIMD3(0, 0, -(lo + hi) / 2) }
            let a = cloud(live, .green), b = cloud(shown, .white)
            DispatchQueue.main.async {
                self.liveNode.geometry = a
                self.modelNode.geometry = b
                self.status = message
            }
        }
    }

    // ICP point-to-plane: khớp khung mới vào mô hình đã có
    private func align(_ samples: [Sample], fx: Float, fy: Float, cx: Float, cy: Float, w: Int, h: Int) -> Bool {
        let gw = w / 4, gh = h / 4
        var ref = [Sample?](repeating: nil, count: gw * gh)
        var zbuf = [Float](repeating: .greatestFiniteMagnitude, count: gw * gh)
        let toCam = pose.inverse
        func cell(_ world: SIMD3<Float>) -> (Int, Float)? {
            let q = toCam * SIMD4(world, 1)
            guard q.z > 0.05 else { return nil }
            let u = Int((q.x * fx / q.z + cx) / 4), v = Int((q.y * fy / q.z + cy) / 4)
            return (u >= 0 && v >= 0 && u < gw && v < gh) ? (v * gw + u, q.z) : nil
        }
        for m in model.values {
            let p = m.p / m.c, n = simd_normalize(m.n)
            if let (i, z) = cell(p), z < zbuf[i] { zbuf[i] = z; ref[i] = Sample(p: p, n: n) }
        }

        var t = pose
        var rms: Float = 1
        var count = 0
        for _ in 0..<8 {
            var center = SIMD3<Float>(), pairs: [(SIMD3<Float>, Sample)] = []
            for j in stride(from: 0, to: samples.count, by: 4) {
                let q4 = t * SIMD4(samples[j].p, 1), n4 = t * SIMD4(samples[j].n, 0)
                let q = SIMD3(q4.x, q4.y, q4.z)
                guard let (i, _) = cell(q), let m = ref[i], simd_distance(q, m.p) < 0.01,
                      simd_dot(SIMD3(n4.x, n4.y, n4.z), m.n) > 0.7 else { continue }
                pairs.append((q, m))
                center += q
            }
            count = pairs.count
            guard count > 150 else { return false }
            center /= Float(count)
            var A = [[Double]](repeating: [Double](repeating: 0, count: 7), count: 6)
            var err: Float = 0
            for (q, m) in pairs {
                let c = simd_cross(q - center, m.n)
                let J: [Double] = [c.x, c.y, c.z, m.n.x, m.n.y, m.n.z].map(Double.init)
                let r = simd_dot(q - m.p, m.n)
                err += r * r
                for a in 0..<6 {
                    for b in 0..<6 { A[a][b] += J[a] * J[b] }
                    A[a][6] -= J[a] * Double(r)
                }
            }
            rms = (err / Float(count)).squareRoot()
            for i in 0..<6 {
                A[i][i] += 1e-6
                for r in 0..<6 where r != i {
                    let f = A[r][i] / A[i][i]
                    for c in i..<7 { A[r][c] -= f * A[i][c] }
                }
            }
            let x = (0..<6).map { Float(A[$0][6] / A[$0][$0]) }
            let rot = SIMD3(x[0], x[1], x[2]), angle = simd_length(rot)
            let q = angle > 1e-7 ? simd_quatf(angle: angle, axis: rot / angle) : simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
            var d = simd_float4x4(q)
            d.columns.3 = SIMD4(center - q.act(center) + SIMD3(x[3], x[4], x[5]), 1)
            t = d * t
        }
        guard rms < 0.0025 else { return false }
        pose = t
        return true
    }

    private func fuse(_ samples: [Sample]) {
        for s in samples {
            let p4 = pose * SIMD4(s.p, 1), n4 = pose * SIMD4(s.n, 0)
            let p = SIMD3(p4.x, p4.y, p4.z)
            let key = SIMD3<Int32>(Int32(floor(p.x * 1000)), Int32(floor(p.y * 1000)), Int32(floor(p.z * 1000)))
            var v = model[key] ?? Voxel()
            if v.c < 50 { v.p += p; v.n += SIMD3(n4.x, n4.y, n4.z); v.c += 1 }
            model[key] = v
        }
    }

    private func flip(_ p: SIMD3<Float>) -> SIMD3<Float> { SIMD3(p.x, -p.y, -p.z) }

    private func cloud(_ pts: [SIMD3<Float>], _ color: UIColor) -> SCNGeometry? {
        if pts.isEmpty { return nil }
        let src = SCNGeometrySource(vertices: pts.map { SCNVector3($0.x, $0.y, $0.z) })
        let el = SCNGeometryElement(indices: (0..<Int32(pts.count)).map { $0 }, primitiveType: .point)
        el.pointSize = 0.001
        el.minimumPointScreenSpaceRadius = 1
        el.maximumPointScreenSpaceRadius = 4
        let g = SCNGeometry(sources: [src], elements: [el])
        g.firstMaterial?.lightingModel = .constant
        g.firstMaterial?.diffuse.contents = color
        return g
    }

    private func write(_ f: Format, name: String) {
        let pts = model.values.filter { $0.c >= 3 }.map { ($0.p / $0.c * 1000, simd_normalize($0.n)) }
        guard !pts.isEmpty else { return }
        let ext: String
        switch f {
        case .plyBinary, .plyText: ext = "ply"
        case .xyz: ext = "xyz"
        case .asc: ext = "asc"
        case .obj: ext = "obj"
        }
        var data = Data()
        if ext == "ply" {
            let kind = f == .plyBinary ? "binary_little_endian" : "ascii"
            let props = ["x", "y", "z", "nx", "ny", "nz"].map { "property float \($0)\n" }.joined()
            data.append(Data("ply\nformat \(kind) 1.0\nelement vertex \(pts.count)\n\(props)end_header\n".utf8))
        }
        var text = ""
        for (p, n) in pts {
            if f == .plyBinary {
                for var v in [p.x, p.y, p.z, n.x, n.y, n.z] { withUnsafeBytes(of: &v) { data.append(contentsOf: $0) } }
            } else if f == .plyText {
                text += "\(p.x) \(p.y) \(p.z) \(n.x) \(n.y) \(n.z)\n"
            } else {
                text += "\(f == .obj ? "v " : "")\(p.x) \(p.y) \(p.z)\n"
            }
        }
        data.append(Data(text.utf8))
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = dir.appendingPathComponent("\(name)_\(Int(Date().timeIntervalSince1970)).\(ext)")
        do {
            try data.write(to: url)
            DispatchQueue.main.async { self.file = url; self.status = "Đã lưu \(pts.count) điểm" }
        } catch {
            DispatchQueue.main.async { self.status = "Lỗi lưu file" }
        }
    }
}
