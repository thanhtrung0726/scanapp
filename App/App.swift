import SwiftUI
import AVFoundation
import SceneKit
import CoreMotion
import CoreImage
import simd

@main
struct Scan3DApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

struct ContentView: View {
    @StateObject private var s = Scanner()
    @State private var show3D = false

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                Color.black
                if show3D {
                    SceneView(scene: s.scene, pointOfView: s.inspectEye, options: [.allowsCameraControl])
                } else {
                    if let img = s.preview {
                        Image(decorative: img, scale: 1, orientation: .up)
                            .resizable()
                            .scaledToFit()
                    }
                    AROverlayView(scene: s.scene, pointOfView: s.arEye)
                        .aspectRatio(s.aspect, contentMode: .fit)
                }
            }
            .clipped()

            Toggle("Xem đám mây 3D", isOn: $show3D).padding(.horizontal)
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

struct AROverlayView: UIViewRepresentable {
    let scene: SCNScene
    let pointOfView: SCNNode

    func makeUIView(context: Context) -> SCNView {
        let v = SCNView()
        v.scene = scene
        v.pointOfView = pointOfView
        v.backgroundColor = .clear
        v.isOpaque = false
        v.allowsCameraControl = false
        v.autoenablesDefaultLighting = false
        return v
    }

    func updateUIView(_ v: SCNView, context: Context) {
        v.pointOfView = pointOfView
    }
}

enum Format: String, CaseIterable {
    case plyBinary = "PLY nhị phân", plyText = "PLY chữ", xyz = "XYZ", asc = "ASC", obj = "OBJ (điểm)"
}

struct Voxel { var p = SIMD3<Float>(), n = SIMD3<Float>(); var c: Float = 0 }
struct Sample { var p: SIMD3<Float>; var n: SIMD3<Float> }

final class Scanner: NSObject, ObservableObject, AVCaptureDataOutputSynchronizerDelegate {
    @Published var near: Float = 200
    @Published var far: Float = 450
    @Published var radius: Float = 120
    @Published var status = "Đang mở camera..."
    @Published var scanning = false
    @Published var file: URL?
    @Published var preview: CGImage?
    @Published var aspect: CGFloat = 3.0 / 4.0

    let scene = SCNScene()
    let arEye = SCNNode()
    let inspectEye = SCNNode()

    private let liveNode = SCNNode()
    private let modelNode = SCNNode()
    private let session = AVCaptureSession()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let depthOutput = AVCaptureDepthDataOutput()
    private var sync: AVCaptureDataOutputSynchronizer?
    private let queue = DispatchQueue(label: "scan")
    private let motion = CMMotionManager()
    private let ciContext = CIContext()

    private var model: [SIMD3<Int32>: Voxel] = [:]
    private var modelSum = SIMD3<Float>()
    private var pose = matrix_identity_float4x4
    private var lastQuat: simd_quatf?
    private var recording = false
    private var frame = 0

    // Chuyển đổi giữa hệ tọa độ camera (+X phải, +Y xuống, +Z tới) và SceneKit (+X phải, +Y lên, -Z tới)
    private let flipMat = simd_float4x4(diagonal: SIMD4<Float>(1, -1, -1, 1))
    // Chuyển đổi giữa hệ tọa độ thiết bị CoreMotion (+X phải, +Y lên, +Z ra màn hình) và camera chân dung
    private let camFromDev = simd_float3x3(diagonal: SIMD3<Float>(-1, -1, 1))

    override init() {
        super.init()
        scene.background.contents = UIColor.clear

        arEye.camera = SCNCamera()
        arEye.camera?.zNear = 0.01
        arEye.camera?.zFar = 5.0
        scene.rootNode.addChildNode(arEye)

        inspectEye.camera = SCNCamera()
        inspectEye.camera?.zNear = 0.01
        inspectEye.camera?.zFar = 5.0
        inspectEye.position = SCNVector3(0, 0, 0.1)
        scene.rootNode.addChildNode(inspectEye)

        scene.rootNode.addChildNode(liveNode)
        scene.rootNode.addChildNode(modelNode)
    }

    func start() {
        AVCaptureDevice.requestAccess(for: .video) { ok in
            if ok { self.queue.async { self.setup() } }
        }
    }

    private func setup() {
        if session.isRunning { return }
        guard let dev = AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front),
              let input = try? AVCaptureDeviceInput(device: dev) else {
            DispatchQueue.main.async { self.status = "Không tìm thấy camera TrueDepth" }
            return
        }

        if motion.isDeviceMotionAvailable && !motion.isDeviceMotionActive {
            motion.deviceMotionUpdateInterval = 1.0 / 60.0
            motion.startDeviceMotionUpdates(using: .xArbitraryZVertical)
        }

        session.beginConfiguration()
        session.sessionPreset = .vga640x480
        if session.canAddInput(input) { session.addInput(input) }

        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }

        depthOutput.isFilteringEnabled = false
        depthOutput.alwaysDiscardsLateDepthData = true
        if session.canAddOutput(depthOutput) { session.addOutput(depthOutput) }

        if let vc = videoOutput.connection(with: .video) ?? videoOutput.connections.first {
            if vc.isVideoOrientationSupported { vc.videoOrientation = .portrait }
            if vc.isVideoMirroringSupported { vc.isVideoMirrored = false }
        }
        if let dc = depthOutput.connection(with: .depthData) ?? depthOutput.connections.first {
            if dc.isVideoOrientationSupported { dc.videoOrientation = .portrait }
            if dc.isVideoMirroringSupported { dc.isVideoMirrored = false }
        }

        let best = dev.activeFormat.supportedDepthDataFormats
            .filter { CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_DepthFloat32 }
            .max { CMVideoFormatDescriptionGetDimensions($0.formatDescription).width
                 < CMVideoFormatDescriptionGetDimensions($1.formatDescription).width }
        if let best = best, (try? dev.lockForConfiguration()) != nil {
            dev.activeDepthDataFormat = best
            dev.unlockForConfiguration()
        }
        session.commitConfiguration()

        sync = AVCaptureDataOutputSynchronizer(dataOutputs: [videoOutput, depthOutput])
        sync?.setDelegate(self, queue: queue)
        session.startRunning()
    }

    func toggle() {
        scanning.toggle()
        let on = scanning
        if !on { self.file = nil }
        queue.async {
            self.recording = on
            if on {
                self.lastQuat = self.currentQuat()
            } else {
                self.write(.plyBinary, name: "goc")
            }
        }
    }

    func reset() {
        queue.async {
            self.model = [:]
            self.modelSum = SIMD3<Float>()
            self.pose = matrix_identity_float4x4
            self.lastQuat = self.currentQuat()
            DispatchQueue.main.async {
                self.modelNode.geometry = nil
                self.file = nil
                self.arEye.simdTransform = matrix_identity_float4x4
                self.inspectEye.position = SCNVector3(0, 0, 0.1)
            }
        }
    }

    func export(_ f: Format) { queue.async { self.write(f, name: "scan") } }

    private func currentQuat() -> simd_quatf? {
        guard let q = motion.deviceMotion?.attitude.quaternion else { return nil }
        return simd_quatf(ix: Float(q.x), iy: Float(q.y), iz: Float(q.z), r: Float(q.w))
    }

    func dataOutputSynchronizer(_ synchronizer: AVCaptureDataOutputSynchronizer,
                                didOutput synchronizedDataCollection: AVCaptureSynchronizedDataCollection) {
        frame += 1

        var cgImage: CGImage?
        var imgAspect: CGFloat?
        if frame % 2 == 0,
           let vData = synchronizedDataCollection.synchronizedData(for: videoOutput) as? AVCaptureSynchronizedSampleBufferData,
           !vData.sampleBufferWasDropped,
           let pb = CMSampleBufferGetImageBuffer(vData.sampleBuffer) {
            let ci = CIImage(cvPixelBuffer: pb)
            cgImage = ciContext.createCGImage(ci, from: ci.extent)
            let vw = CVPixelBufferGetWidth(pb), vh = CVPixelBufferGetHeight(pb)
            if vh > 0 { imgAspect = CGFloat(vw) / CGFloat(vh) }
        }

        guard let dData = synchronizedDataCollection.synchronizedData(for: depthOutput) as? AVCaptureSynchronizedDepthData,
              !dData.depthDataWasDropped else {
            if let cgImage {
                DispatchQueue.main.async {
                    self.preview = cgImage
                    if let imgAspect { self.aspect = imgAspect }
                }
            }
            return
        }

        let data = dData.depthData.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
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
        let yfov = 2.0 * atan(Double(h) / (2.0 * Double(fy))) * 180.0 / .pi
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
            let qNow = currentQuat()
            if model.isEmpty {
                fuse(samples)
                lastQuat = qNow
                message = "Đang quét: \(model.count) điểm"
            } else {
                let pred = predictedPose(qNow: qNow)
                if align(samples, initPose: pred, fx: fx, fy: fy, cx: cx, cy: cy, w: w, h: h) ||
                   align(samples, initPose: pose, fx: fx, fy: fy, cx: cx, cy: cy, w: w, h: h) {
                    fuse(samples)
                    lastQuat = qNow
                    message = "Đang quét: \(model.count) điểm"
                } else {
                    message = "MẤT BÁM - xoay chậm lại về vị trí cũ"
                }
            }
        }

        let currentEye = flipMat * pose * flipMat
        let centerScn = model.isEmpty
            ? SIMD3<Float>(0, 0, -(lo + hi) / 2)
            : flip(modelSum / Float(model.count))

        var liveGeo: SCNGeometry?
        var modelGeo: SCNGeometry?
        let updateCloud = (frame % 3 == 0)
        if updateCloud {
            let live: [SIMD3<Float>] = recording ? [] : samples.map {
                let p4 = pose * SIMD4($0.p, 1)
                return flip(SIMD3(p4.x, p4.y, p4.z))
            }
            let shown = model.values.filter { $0.c >= 2 }.map { flip($0.p / $0.c) }
            liveGeo = cloud(live, .green)
            modelGeo = cloud(shown, .white)
        }

        let modelCount = model.count
        DispatchQueue.main.async {
            if let cgImage { self.preview = cgImage }
            if let imgAspect { self.aspect = imgAspect }
            self.arEye.camera?.fieldOfView = CGFloat(yfov)
            self.arEye.simdTransform = currentEye
            if updateCloud {
                self.liveNode.geometry = liveGeo
                self.modelNode.geometry = modelGeo
                self.status = message
                if modelCount < 500 {
                    self.inspectEye.position = SCNVector3(centerScn.x, centerScn.y, centerScn.z + 0.35)
                }
            }
        }
    }

    private func predictedPose(qNow: simd_quatf?) -> simd_float4x4 {
        guard let q0 = lastQuat, let q1 = qNow, !model.isEmpty else { return pose }
        let rDevDelta = simd_float3x3(q0.inverse * q1)
        let rCamDelta = camFromDev * rDevDelta * camFromDev
        let rOld = simd_float3x3(
            SIMD3(pose.columns.0.x, pose.columns.0.y, pose.columns.0.z),
            SIMD3(pose.columns.1.x, pose.columns.1.y, pose.columns.1.z),
            SIMD3(pose.columns.2.x, pose.columns.2.y, pose.columns.2.z)
        )
        let rNew = rOld * rCamDelta
        let cWorld = modelSum / Float(model.count)
        let cCam4 = pose.inverse * SIMD4(cWorld, 1)
        let tNew = cWorld - rNew * SIMD3(cCam4.x, cCam4.y, cCam4.z)
        return simd_float4x4(
            SIMD4(rNew.columns.0, 0),
            SIMD4(rNew.columns.1, 0),
            SIMD4(rNew.columns.2, 0),
            SIMD4(tNew, 1)
        )
    }

    // ICP point-to-plane: khớp khung mới vào mô hình đã có
    private func align(_ samples: [Sample], initPose: simd_float4x4,
                       fx: Float, fy: Float, cx: Float, cy: Float, w: Int, h: Int) -> Bool {
        let gw = w / 4, gh = h / 4
        var ref = [Sample?](repeating: nil, count: gw * gh)
        var zbuf = [Float](repeating: .greatestFiniteMagnitude, count: gw * gh)
        let toCam = initPose.inverse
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

        var t = initPose
        var rms: Float = 1
        var count = 0
        for _ in 0..<8 {
            var center = SIMD3<Float>(), pairs: [(SIMD3<Float>, Sample)] = []
            for j in stride(from: 0, to: samples.count, by: 4) {
                let q4 = t * SIMD4(samples[j].p, 1), n4 = t * SIMD4(samples[j].n, 0)
                let q = SIMD3(q4.x, q4.y, q4.z)
                guard let (i, _) = cell(q), let m = ref[i], simd_distance(q, m.p) < 0.015,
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
            if v.c == 0 { modelSum += p }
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
