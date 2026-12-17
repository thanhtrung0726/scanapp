import SwiftUI
import AVFoundation
import AVKit
import MediaPlayer
import SceneKit
import CoreMotion
import simd

@main
struct Scan3DApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

enum ScanPhase {
    case idle
    case scanning
    case finished
}

enum ScanAlert: Equatable {
    case none
    case tooFar(Int)
    case lost
}

struct ContentView: View {
    @StateObject private var s = Scanner()
    @State private var confirmDelete = false

    var body: some View {
        VStack(spacing: 10) {
            ZStack(alignment: .top) {
                Color.black
                if s.phase == .finished {
                    SceneView(scene: s.scene, pointOfView: s.inspectEye, options: [.allowsCameraControl])
                } else {
                    CameraPreviewView(session: s.session) { s.volumePressed() }
                        .aspectRatio(3.0 / 4.0, contentMode: .fit)
                    AROverlayView(scene: s.scene, pointOfView: s.arEye)
                        .aspectRatio(3.0 / 4.0, contentMode: .fit)
                }

                if s.phase == .scanning {
                    switch s.alert {
                    case .tooFar(let limitMm):
                        Text("Quá xa (> \(limitMm) mm) — đưa máy lại gần (đang giữ bám)")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Color.orange.opacity(0.92))
                            .cornerRadius(10)
                            .padding(.top, 12)
                    case .lost:
                        Text("Mất bám — xoay chậm về góc cũ")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Color.red.opacity(0.92))
                            .cornerRadius(10)
                            .padding(.top, 12)
                    case .none:
                        EmptyView()
                    }
                }
            }
            .clipped()

            Text(s.status)
                .font(.footnote)
                .monospacedDigit()
                .padding(.horizontal)

            switch s.phase {
            case .idle:
                HStack {
                    Text("Độ sâu \(Int(s.depth)) mm")
                        .font(.caption)
                        .monospacedDigit()
                        .frame(width: 112, alignment: .leading)
                    Slider(value: $s.depth, in: 200...400, step: 10)
                }
                .padding(.horizontal)

                Button("Quét") { s.startScan() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

            case .scanning:
                Button("Dừng") { s.stopScan() }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.large)

            case .finished:
                HStack(spacing: 20) {
                    Menu("Xuất file") {
                        ForEach(Format.allCases, id: \.self) { f in
                            Button(f.rawValue) { s.export(f) }
                        }
                    }
                    .buttonStyle(.borderedProminent)

                    Button("Xóa", role: .destructive) { confirmDelete = true }
                        .buttonStyle(.bordered)
                }
                if let url = s.file {
                    ShareLink("Gửi \(url.lastPathComponent)", item: url)
                }
            }
        }
        .padding(.bottom)
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true; s.start() }
        .onChange(of: s.depth) { v in s.setDepth(v) }
        .alert("Xóa bản quét này?", isPresented: $confirmDelete) {
            Button("Xóa", role: .destructive) { s.reset() }
            Button("Không", role: .cancel) {}
        } message: {
            Text("Dữ liệu vừa quét sẽ bị xóa để quét lại từ đầu.")
        }
    }
}

final class LegacyVolumeButtonHandler: NSObject {
    private var obs: NSKeyValueObservation?
    private weak var volumeView: MPVolumeView?
    private var ignoringNext = false
    private var lastTrigger: TimeInterval = 0
    private let onTrigger: () -> Void

    init(host: UIView, onTrigger: @escaping () -> Void) {
        self.onTrigger = onTrigger
        super.init()

        let audio = AVAudioSession.sharedInstance()
        try? audio.setCategory(.ambient, options: .mixWithOthers)
        try? audio.setActive(true)

        let mv = MPVolumeView(frame: CGRect(x: -2000, y: -2000, width: 1, height: 1))
        mv.alpha = 0.01
        mv.isUserInteractionEnabled = false
        host.addSubview(mv)
        volumeView = mv

        obs = audio.observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            guard let self, let vol = change.newValue else { return }
            if self.ignoringNext {
                self.ignoringNext = false
                return
            }
            let now = CACurrentMediaTime()
            if now - self.lastTrigger > 0.45 {
                self.lastTrigger = now
                DispatchQueue.main.async { self.onTrigger() }
            }
            if vol <= 0.05 || vol >= 0.95 {
                DispatchQueue.main.async {
                    if let slider = self.volumeView?.subviews.compactMap({ $0 as? UISlider }).first {
                        self.ignoringNext = true
                        slider.value = 0.5
                    }
                }
            }
        }
    }

    deinit {
        obs?.invalidate()
        volumeView?.removeFromSuperview()
    }
}

final class PreviewHostView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    var onVolumeTrigger: (() -> Void)?

    private var captureInteraction: AnyObject?
    private var legacyHandler: LegacyVolumeButtonHandler?
    private var lastTrigger: TimeInterval = 0

    override func layoutSubviews() {
        super.layoutSubviews()
        if let conn = previewLayer.connection {
            if conn.isVideoOrientationSupported { conn.videoOrientation = .portrait }
            if conn.isVideoMirroringSupported {
                conn.automaticallyAdjustsVideoMirroring = false
                conn.isVideoMirrored = false
            }
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            setupVolumeControls()
        } else {
            if #available(iOS 17.2, *), let inter = captureInteraction as? UIInteraction {
                removeInteraction(inter)
            }
            captureInteraction = nil
            legacyHandler = nil
        }
    }

    private func setupVolumeControls() {
        guard captureInteraction == nil && legacyHandler == nil else { return }
        if #available(iOS 17.2, *) {
            let inter = AVCaptureEventInteraction(
                primary: { [weak self] event in
                    if event.phase == .ended { self?.fireVolume() }
                },
                secondary: { [weak self] event in
                    if event.phase == .ended { self?.fireVolume() }
                }
            )
            inter.isEnabled = true
            addInteraction(inter)
            captureInteraction = inter
        } else {
            legacyHandler = LegacyVolumeButtonHandler(host: self) { [weak self] in
                self?.fireVolume()
            }
        }
    }

    private func fireVolume() {
        let now = CACurrentMediaTime()
        guard now - lastTrigger > 0.45 else { return }
        lastTrigger = now
        DispatchQueue.main.async { [weak self] in
            self?.onVolumeTrigger?()
        }
    }
}

struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession
    let onVolumeTrigger: () -> Void

    func makeUIView(context: Context) -> PreviewHostView {
        let v = PreviewHostView()
        v.previewLayer.session = session
        v.previewLayer.videoGravity = .resizeAspect
        v.onVolumeTrigger = onVolumeTrigger
        return v
    }

    func updateUIView(_ v: PreviewHostView, context: Context) {
        if v.previewLayer.session !== session {
            v.previewLayer.session = session
        }
        v.onVolumeTrigger = onVolumeTrigger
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
    case stl = "STL (Mesh)"
    case obj = "OBJ (Mesh)"
    case plyBinary = "PLY nhị phân (Điểm)"
    case plyText = "PLY chữ (Điểm)"
    case xyz = "XYZ (Điểm)"
    case asc = "ASC (Điểm)"
}

struct Sample {
    var p: SIMD3<Float>
    var n: SIMD3<Float>
}

struct ICPPoint {
    var p: SIMD3<Float>
    var n: SIMD3<Float>
    var w: Float
}

final class Scanner: NSObject, ObservableObject, AVCaptureDepthDataOutputDelegate {
    @Published var depth: Float = 360
    @Published var phase: ScanPhase = .idle
    @Published var status = "Đang mở camera..."
    @Published var alert: ScanAlert = .none
    @Published var file: URL?

    let scene = SCNScene()
    let arEye = SCNNode()
    let inspectEye = SCNNode()
    let session = AVCaptureSession()

    private let liveNode = SCNNode()
    private let modelNode = SCNNode()
    private let depthOutput = AVCaptureDepthDataOutput()
    private let queue = DispatchQueue(label: "scan", qos: .userInteractive)
    private let meshQueue = DispatchQueue(label: "mesh", qos: .userInitiated)
    private let motion = CMMotionManager()

    private let mesher = TSDFMesher()
    private var lastMesh = MeshData()
    private var isMeshing = false
    private var scanGeneration = 0

    // Hệ mốc ICP phân khối 3 mm không giới hạn điểm (không còn dictionary 1 mm gây lag ở 400k điểm)
    private var icpBlocks: [SIMD3<Int32>: [ICPPoint]] = [:]
    private var icpIndex: [SIMD3<Int32>: (SIMD3<Int32>, Int)] = [:]
    private var icpSum = SIMD3<Float>()
    private var icpCount = 0

    private var pose = matrix_identity_float4x4
    private var lastKeyframePose = matrix_identity_float4x4
    private var keyframeCount = 0
    private var integratedFrames = 0
    private var lostFrames = 0
    private var lastQuat: simd_quatf?
    private var currentDepthLimit: Float = 360
    private var currentPhase: ScanPhase = .idle
    private var frame = 0

    // Hệ tọa độ camera (+X phải, +Y xuống, +Z tới) <-> SceneKit (+X phải, +Y lên, -Z tới)
    private let flipMat = simd_float4x4(diagonal: SIMD4<Float>(1, -1, -1, 1))
    // Hệ tọa độ CoreMotion (+X phải, +Y lên, +Z ra màn hình) <-> camera chân dung
    private let camFromDev = simd_float3x3(diagonal: SIMD3<Float>(-1, -1, 1))

    override init() {
        super.init()
        scene.background.contents = UIColor.clear

        let ambNode = SCNNode()
        let amb = SCNLight()
        amb.type = .ambient
        amb.intensity = 350
        ambNode.light = amb
        scene.rootNode.addChildNode(ambNode)

        let topNode = SCNNode()
        let top = SCNLight()
        top.type = .directional
        top.intensity = 550
        topNode.light = top
        topNode.eulerAngles = SCNVector3(-0.6, 0.4, 0)
        scene.rootNode.addChildNode(topNode)

        arEye.camera = SCNCamera()
        arEye.camera?.zNear = 0.01
        arEye.camera?.zFar = 5.0
        let arLight = SCNLight()
        arLight.type = .directional
        arLight.intensity = 500
        arEye.light = arLight
        scene.rootNode.addChildNode(arEye)

        inspectEye.camera = SCNCamera()
        inspectEye.camera?.zNear = 0.01
        inspectEye.camera?.zFar = 5.0
        inspectEye.position = SCNVector3(0, 0, 0.1)
        let inspectLight = SCNLight()
        inspectLight.type = .directional
        inspectLight.intensity = 450
        inspectEye.light = inspectLight
        scene.rootNode.addChildNode(inspectEye)

        scene.rootNode.addChildNode(liveNode)
        scene.rootNode.addChildNode(modelNode)
    }

    func start() {
        AVCaptureDevice.requestAccess(for: .video) { ok in
            if ok { self.queue.async { self.setup() } }
        }
    }

    func setDepth(_ v: Float) {
        let clamped = min(400, max(200, v))
        queue.async { self.currentDepthLimit = clamped }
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

        depthOutput.isFilteringEnabled = false
        depthOutput.alwaysDiscardsLateDepthData = true
        depthOutput.setDelegate(self, callbackQueue: queue)
        if session.canAddOutput(depthOutput) { session.addOutput(depthOutput) }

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
        session.startRunning()
    }

    func volumePressed() {
        switch phase {
        case .idle: startScan()
        case .scanning: stopScan()
        case .finished: break
        }
    }

    func startScan() {
        guard phase == .idle else { return }
        let chosenDepth = min(400, max(200, depth))
        phase = .scanning
        alert = .none
        file = nil

        queue.async {
            self.scanGeneration += 1
            self.currentDepthLimit = chosenDepth
            self.currentPhase = .scanning
            self.icpBlocks = [:]
            self.icpBlocks.reserveCapacity(512)
            self.icpIndex = [:]
            self.icpIndex.reserveCapacity(65536)
            self.icpSum = SIMD3<Float>()
            self.icpCount = 0
            self.mesher.reset()
            self.lastMesh = MeshData()
            self.isMeshing = false
            self.pose = matrix_identity_float4x4
            self.lastKeyframePose = matrix_identity_float4x4
            self.keyframeCount = 0
            self.integratedFrames = 0
            self.lostFrames = 0
            self.lastQuat = self.currentQuat()

            DispatchQueue.main.async {
                self.liveNode.geometry = nil
                self.modelNode.geometry = nil
                self.arEye.simdTransform = matrix_identity_float4x4
                self.alert = .none
                self.status = "Đưa vật vào trong \(Int(chosenDepth)) mm để bắt đầu..."
            }
        }
    }

    func stopScan() {
        guard phase == .scanning else { return }
        phase = .finished
        alert = .none
        file = nil

        queue.async {
            self.currentPhase = .finished
            let snap = self.mesher.makeSnapshot()
            let gen = self.scanGeneration
            DispatchQueue.main.async {
                self.liveNode.geometry = nil
                self.alert = .none
                self.status = "Đang hoàn thiện mesh mịn..."
            }

            self.meshQueue.async {
                var finalMesh = snap.map {
                    TSDFMesher.extractMesh(from: $0, minObs: 5, minAvgWeight: 12, smoothPasses: 2, filterDust: true)
                } ?? MeshData()
                // Dự phòng nếu người dùng bấm dừng quá nhanh (< 1 giây) trước khi đủ 5 lượt quét
                if finalMesh.indices.isEmpty, let snap {
                    finalMesh = TSDFMesher.extractMesh(from: snap, minObs: 2, minAvgWeight: 4, smoothPasses: 2, filterDust: true)
                }
                var centerScn = SIMD3<Float>()
                if !finalMesh.vertices.isEmpty {
                    var sum = SIMD3<Float>()
                    for v in finalMesh.vertices { sum += self.flip(v) }
                    centerScn = sum / Float(finalMesh.vertices.count)
                }
                let geo = TSDFMesher.makeSceneGeometry(finalMesh, flip: { self.flip($0) }, offset: -centerScn, alpha: 1.0)
                let triCount = finalMesh.indices.count / 3
                DispatchQueue.main.async {
                    guard self.phase == .finished else { return }
                    if let geo { self.modelNode.geometry = geo }
                    self.inspectEye.position = SCNVector3(0, 0, 0.35)
                    self.status = triCount > 0 ? "Hoàn tất: \(triCount) mặt" : "Chưa thu được bề mặt (cần quét lâu hơn chút)"
                }
                self.queue.async {
                    if self.scanGeneration == gen {
                        self.lastMesh = finalMesh
                        if !finalMesh.vertices.isEmpty {
                            self.write(.plyBinary, name: "goc")
                        }
                    }
                }
            }
        }
    }

    func reset() {
        phase = .idle
        alert = .none
        file = nil
        queue.async {
            self.scanGeneration += 1
            self.currentPhase = .idle
            self.icpBlocks = [:]
            self.icpBlocks.reserveCapacity(512)
            self.icpIndex = [:]
            self.icpIndex.reserveCapacity(65536)
            self.icpSum = SIMD3<Float>()
            self.icpCount = 0
            self.mesher.reset()
            self.lastMesh = MeshData()
            self.isMeshing = false
            self.pose = matrix_identity_float4x4
            self.lastKeyframePose = matrix_identity_float4x4
            self.keyframeCount = 0
            self.integratedFrames = 0
            self.lostFrames = 0
            self.lastQuat = self.currentQuat()
            DispatchQueue.main.async {
                self.liveNode.geometry = nil
                self.modelNode.geometry = nil
                self.arEye.simdTransform = matrix_identity_float4x4
                self.inspectEye.position = SCNVector3(0, 0, 0.35)
                self.alert = .none
                self.status = "Sẵn sàng quét"
            }
        }
    }

    func export(_ f: Format) { queue.async { self.write(f, name: "scan") } }

    private func currentQuat() -> simd_quatf? {
        guard let q = motion.deviceMotion?.attitude.quaternion else { return nil }
        return simd_quatf(ix: Float(q.x), iy: Float(q.y), iz: Float(q.z), r: Float(q.w))
    }

    func depthDataOutput(_ o: AVCaptureDepthDataOutput, didOutput depthData: AVDepthData,
                         timestamp: CMTime, connection: AVCaptureConnection) {
        if currentPhase == .finished { return }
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
        let yfov = 2.0 * atan(Double(h) / (2.0 * Double(fy))) * 180.0 / .pi

        let lo: Float = 0.15
        let hiLimitMm = min(400, max(200, currentDepthLimit))
        let hi: Float = hiLimitMm / 1000.0

        @inline(__always)
        func depthAt(_ x: Int, _ y: Int) -> Float {
            base.advanced(by: y * row).assumingMemoryBound(to: Float32.self)[x]
        }
        @inline(__always)
        func point(_ x: Int, _ y: Int, _ z: Float) -> SIMD3<Float> {
            SIMD3((Float(x) - cx) * z / fx, (Float(y) - cy) * z / fy, z)
        }

        // Lọc điểm chính xác cao trong vùng <= 40 cm (biên ngang rộng +-19 cm để lấy model lớn)
        var scanSamples: [Sample] = []
        scanSamples.reserveCapacity(6000)
        for y in stride(from: 2, to: h - 2, by: 2) {
            for x in stride(from: 2, to: w - 2, by: 2) {
                let z = depthAt(x, y)
                guard z > lo, z <= hi else { continue }

                // Lọc điểm bay qua vách sâu nhưng KHÔNG đục lỗ bề mặt cong/nghiêng
                let zl = depthAt(x - 1, y), zr = depthAt(x + 1, y)
                let zu = depthAt(x, y - 1), zd = depthAt(x, y + 1)
                guard abs(zl - z) < 0.0028, abs(zr - z) < 0.0028,
                      abs(zu - z) < 0.0028, abs(zd - z) < 0.0028 else { continue }

                // Tính pháp tuyến bằng khoảng cách 2 pixel (ổn định nhiễu IR như bản efd34a0)
                let a = depthAt(x - 2, y), b = depthAt(x + 2, y)
                let c = depthAt(x, y - 2), d = depthAt(x, y + 2)
                guard abs(a - z) < 0.0046, abs(b - z) < 0.0046,
                      abs(c - z) < 0.0046, abs(d - z) < 0.0046 else { continue }

                // Trung bình vi mô đồng phẳng chặt (1.1 mm) giúp mặt sáp mịn mà không làm bo trước góc nhỏ 1.5 mm
                var zAvg = z, zW: Float = 1.0
                if abs(zl - z) < 0.0011 { zAvg += zl; zW += 1.0 }
                if abs(zr - z) < 0.0011 { zAvg += zr; zW += 1.0 }
                if abs(zu - z) < 0.0011 { zAvg += zu; zW += 1.0 }
                if abs(zd - z) < 0.0011 { zAvg += zd; zW += 1.0 }

                let p = point(x, y, zAvg / zW)
                guard abs(p.x) < 0.19, abs(p.y) < 0.19 else { continue }

                // Pháp tuyến thích nghi: dùng sải 2 px trên mặt phẳng và tự siết về 1 px ngay sát cạnh sắc
                let dxVec = (abs(a - z) < 0.0024 && abs(b - z) < 0.0024)
                    ? (point(x + 2, y, b) - point(x - 2, y, a))
                    : (point(x + 1, y, zr) - point(x - 1, y, zl))
                let dyVec = (abs(c - z) < 0.0024 && abs(d - z) < 0.0024)
                    ? (point(x, y + 2, d) - point(x, y - 2, c))
                    : (point(x, y + 1, zd) - point(x, y - 1, zu))
                var n = simd_normalize(simd_cross(dxVec, dyVec))
                if simd_dot(n, p) > 0 { n = -n }
                if -simd_dot(n, simd_normalize(p)) > 0.34 {
                    scanSamples.append(Sample(p: p, n: n))
                }
            }
        }

        // Vùng đệm bám từ xa (40–68 cm): chỉ dùng để GIỮ BÁM khi lỡ đưa máy ra quá xa, tuyệt đối không tích hợp vào mesh
        var farTrackSamples: [Sample] = []
        if scanSamples.count < 320 && (currentPhase == .scanning && icpCount > 0 || currentPhase == .idle) {
            farTrackSamples.reserveCapacity(1800)
            for y in stride(from: 4, to: h - 4, by: 4) {
                for x in stride(from: 4, to: w - 4, by: 4) {
                    let z = depthAt(x, y)
                    guard z > lo, z <= 0.68 else { continue }
                    let a = depthAt(x - 2, y), b = depthAt(x + 2, y)
                    let c = depthAt(x, y - 2), d = depthAt(x, y + 2)
                    guard abs(a - z) < 0.0060, abs(b - z) < 0.0060,
                          abs(c - z) < 0.0060, abs(d - z) < 0.0060 else { continue }
                    let p = point(x, y, z)
                    guard abs(p.x) < 0.28, abs(p.y) < 0.28 else { continue }
                    var n = simd_normalize(simd_cross(point(x + 2, y, b) - point(x - 2, y, a),
                                                      point(x, y + 2, d) - point(x, y - 2, c)))
                    if simd_dot(n, p) > 0 { n = -n }
                    if -simd_dot(n, simd_normalize(p)) > 0.30 {
                        farTrackSamples.append(Sample(p: p, n: n))
                    }
                }
            }
        }

        var message = ""
        var frameAlert: ScanAlert = .none

        if currentPhase == .idle {
            if scanSamples.count >= 300 {
                message = "Xem trước: \(scanSamples.count) điểm (trong \(Int(hiLimitMm)) mm)"
            } else if farTrackSamples.count >= 200 {
                message = "Quá xa (> \(Int(hiLimitMm)) mm) — đưa máy lại gần hơn"
            } else {
                message = "Đưa vật thể vào khung hình (15–\(Int(hiLimitMm)) mm)"
            }
        } else if currentPhase == .scanning {
            let qNow = currentQuat()

            if icpCount == 0 {
                if scanSamples.count >= 320 {
                    fuseICP(scanSamples)
                    mesher.integrate(samples: scanSamples, pose: pose)
                    lastKeyframePose = pose
                    keyframeCount = 1
                    integratedFrames = 1
                    lostFrames = 0
                    lastQuat = qNow
                    message = "Đang khởi tạo... (góc #1)"
                } else {
                    frameAlert = .tooFar(Int(hiLimitMm))
                    message = "Đưa vật vào trong \(Int(hiLimitMm)) mm để bắt đầu quét"
                }
            } else {
                let isTooFarNow = scanSamples.count < 320
                let trackSet = isTooFarNow ? farTrackSamples : scanSamples

                if trackSet.count >= 200 {
                    let pred = predictedPose(qNow: qNow)
                    let rotDiff = simd_length(SIMD3(
                        pred.columns.0.x - pose.columns.0.x,
                        pred.columns.0.y - pose.columns.0.y,
                        pred.columns.0.z - pose.columns.0.z
                    ))
                    let recovering = (lostFrames > 0)
                    let rms = align(trackSet, initPose: pred, prevPose: pose, recovering: recovering,
                                    fx: fx, fy: fy, cx: cx, cy: cy, w: w, h: h)
                        ?? (rotDiff > 0.015 ? align(trackSet, initPose: pose, prevPose: pose, recovering: recovering,
                                                    fx: fx, fy: fy, cx: cx, cy: cy, w: w, h: h) : nil)

                    if let rms {
                        lastQuat = qNow
                        lostFrames = 0
                        if isTooFarNow {
                            // Quá xa > 40 cm: giữ bám tuyệt đối, cảnh báo, KHÔNG tích hợp sai số
                            frameAlert = .tooFar(Int(hiLimitMm))
                            message = "Quá xa (> \(Int(hiLimitMm)) mm) · \(lastMesh.indices.count / 3) mặt"
                        } else {
                            let kfRot = rotationAngle(lastKeyframePose, pose)
                            let kfTrans = simd_distance(
                                SIMD3(lastKeyframePose.columns.3.x, lastKeyframePose.columns.3.y, lastKeyframePose.columns.3.z),
                                SIMD3(pose.columns.3.x, pose.columns.3.y, pose.columns.3.z)
                            )
                            let isNewAngle = (keyframeCount < 10) || kfRot >= 0.012 || kfTrans >= 0.0014
                            if isNewAngle && rms < 0.0020 {
                                fuseICP(scanSamples)
                                lastKeyframePose = pose
                                keyframeCount += 1
                            }
                            if rms < 0.0021 {
                                mesher.integrate(samples: scanSamples, pose: pose)
                                integratedFrames += 1
                            }
                            message = "Đang quét: \(lastMesh.indices.count / 3) mặt · \(integratedFrames) lượt IR"
                        }
                    } else {
                        lostFrames += 1
                        frameAlert = isTooFarNow ? .tooFar(Int(hiLimitMm)) : .lost
                        message = isTooFarNow
                            ? "Quá xa (> \(Int(hiLimitMm)) mm) — đưa máy lại gần"
                            : "Mất bám — xoay chậm về góc cũ"
                    }
                } else {
                    lostFrames += 1
                    frameAlert = .tooFar(Int(hiLimitMm))
                    message = "Quá xa (> \(Int(hiLimitMm)) mm) — đưa máy lại gần"
                }
            }
        }

        let currentEye = flipMat * pose * flipMat

        // Điểm xem trước chỉ hiện khi idle (hoặc nửa giây đầu chưa có mesh) để lúc quét chỉ có lớp sáp xanh mịn
        let showLivePoints = (frame % 3 == 0) && (currentPhase == .idle || (currentPhase == .scanning && lastMesh.indices.isEmpty && frameAlert == .none))
        var liveGeo: SCNGeometry?
        if showLivePoints {
            let ptsSource = scanSamples
            if !ptsSource.isEmpty {
                var live: [SIMD3<Float>] = []
                live.reserveCapacity(ptsSource.count)
                for s in ptsSource {
                    let p4 = pose * SIMD4(s.p, 1)
                    live.append(flip(SIMD3(p4.x, p4.y, p4.z)))
                }
                liveGeo = cloud(live, UIColor(red: 0.22, green: 0.85, blue: 0.45, alpha: 0.85))
            }
        }

        // Dựng lưới sáp live nguyên độ phân giải 1:1 mỗi 6 frame (nhạy như bản efd34a0 nhưng giữ đa lượt >= 4)
        if currentPhase == .scanning && !isMeshing && frame % 6 == 0, let snap = mesher.makeSnapshot() {
            isMeshing = true
            let gen = scanGeneration
            meshQueue.async {
                let mesh = TSDFMesher.extractMesh(from: snap, minObs: 4, minAvgWeight: 8, smoothPasses: 1, filterDust: false)
                let geo = TSDFMesher.makeSceneGeometry(mesh, flip: { self.flip($0) }, alpha: 0.90)
                DispatchQueue.main.async {
                    guard self.phase == .scanning else { return }
                    if let geo {
                        self.liveNode.geometry = nil
                        self.modelNode.geometry = geo
                    }
                }
                self.queue.async {
                    if self.scanGeneration == gen {
                        self.lastMesh = mesh
                    }
                    self.isMeshing = false
                }
            }
        }

        let frameCopy = frame
        let alertCopy = frameAlert
        let clearLiveNow = (currentPhase == .scanning && frameAlert != .none)
        DispatchQueue.main.async {
            self.arEye.camera?.fieldOfView = CGFloat(yfov)
            self.arEye.simdTransform = currentEye
            if showLivePoints {
                self.liveNode.geometry = liveGeo
            } else if clearLiveNow {
                self.liveNode.geometry = nil
            }
            if self.alert != alertCopy {
                self.alert = alertCopy
            }
            if showLivePoints || frameCopy % 3 == 0 {
                self.status = message
            }
        }
    }

    private func predictedPose(qNow: simd_quatf?) -> simd_float4x4 {
        guard let q0 = lastQuat, let q1 = qNow, icpCount > 0 else { return pose }
        let rDevDelta = simd_float3x3(q0.inverse * q1)
        let rCamDelta = camFromDev * rDevDelta * camFromDev
        let rOld = simd_float3x3(
            SIMD3(pose.columns.0.x, pose.columns.0.y, pose.columns.0.z),
            SIMD3(pose.columns.1.x, pose.columns.1.y, pose.columns.1.z),
            SIMD3(pose.columns.2.x, pose.columns.2.y, pose.columns.2.z)
        )
        let rNew = rOld * rCamDelta
        let cWorld = icpSum / Float(icpCount)
        let cCam4 = pose.inverse * SIMD4(cWorld, 1)
        let tNew = cWorld - rNew * SIMD3(cCam4.x, cCam4.y, cCam4.z)
        return simd_float4x4(
            SIMD4(rNew.columns.0, 0),
            SIMD4(rNew.columns.1, 0),
            SIMD4(rNew.columns.2, 0),
            SIMD4(tNew, 1)
        )
    }

    private func rotationAngle(_ a: simd_float4x4, _ b: simd_float4x4) -> Float {
        let trace = a.columns.0.x * b.columns.0.x + a.columns.0.y * b.columns.0.y + a.columns.0.z * b.columns.0.z
                  + a.columns.1.x * b.columns.1.x + a.columns.1.y * b.columns.1.y + a.columns.1.z * b.columns.1.z
                  + a.columns.2.x * b.columns.2.x + a.columns.2.y * b.columns.2.y + a.columns.2.z * b.columns.2.z
        return acos(max(-1.0, min(1.0, (trace - 1.0) * 0.5)))
    }

    // ICP point-to-plane Huber bền bỉ trên hệ mốc phân khối 3 mm (tốc độ hằng định không giới hạn điểm)
    private func align(_ samples: [Sample], initPose: simd_float4x4, prevPose: simd_float4x4, recovering: Bool,
                       fx: Float, fy: Float, cx: Float, cy: Float, w: Int, h: Int) -> Float? {
        let gw = w / 4, gh = h / 4
        var ref = [Sample?](repeating: nil, count: gw * gh)
        var zbuf = [Float](repeating: .greatestFiniteMagnitude, count: gw * gh)

        func projectRef(using camPose: simd_float4x4) {
            for i in 0..<ref.count { ref[i] = nil; zbuf[i] = .greatestFiniteMagnitude }
            let toCam = camPose.inverse
            let camFwd = SIMD3(camPose.columns.2.x, camPose.columns.2.y, camPose.columns.2.z)
            let tanHalfX = Float(w) / (2.0 * fx) + 0.14
            let tanHalfY = Float(h) / (2.0 * fy) + 0.14
            for (bk, block) in icpBlocks {
                let bc = SIMD3<Float>(Float(bk.x * 8 + 4), Float(bk.y * 8 + 4), Float(bk.z * 8 + 4)) / 333.0
                let qbc = toCam * SIMD4(bc, 1)
                guard qbc.z > 0.03,
                      abs(qbc.x) < qbc.z * tanHalfX + 0.04,
                      abs(qbc.y) < qbc.z * tanHalfY + 0.04 else { continue }
                for m in block {
                    guard simd_dot(camFwd, m.n) < 0.28 else { continue }
                    let q = toCam * SIMD4(m.p, 1)
                    guard q.z > 0.05 else { continue }
                    let u = Int((q.x * fx / q.z + cx) / 4), v = Int((q.y * fy / q.z + cy) / 4)
                    guard u >= 0 && v >= 0 && u < gw && v < gh else { continue }
                    let i = v * gw + u
                    if q.z < zbuf[i] { zbuf[i] = q.z; ref[i] = Sample(p: m.p, n: m.n) }
                }
            }
        }

        let sampleStep = max(1, samples.count / 850)
        var t = initPose
        var rms: Float = 1
        var count = 0
        let totalIters = recovering ? 10 : 8

        for iter in 0..<totalIters {
            if iter == 0 || iter == 4 || iter == 7 { projectRef(using: t) }
            let toCam = t.inverse
            let maxDist: Float = iter < 3 ? (recovering ? 0.055 : 0.035) : 0.012

            var center = SIMD3<Float>()
            var pairs: [(SIMD3<Float>, Sample)] = []
            pairs.reserveCapacity(900)

            for j in stride(from: 0, to: samples.count, by: sampleStep) {
                let q4 = t * SIMD4(samples[j].p, 1), n4 = t * SIMD4(samples[j].n, 0)
                let q = SIMD3(q4.x, q4.y, q4.z)
                let qc = toCam * SIMD4(q, 1)
                guard qc.z > 0.05 else { continue }
                let u = Int((qc.x * fx / qc.z + cx) / 4), v = Int((qc.y * fy / qc.z + cy) / 4)
                guard u >= 1 && v >= 1 && u < gw - 1 && v < gh - 1 else { continue }

                // Tra ô trung tâm; nếu trống (góc quay mới) tra thêm 4 ô lân cận để giữ bám mượt
                let idx = v * gw + u
                let cand = ref[idx] ?? ref[idx - 1] ?? ref[idx + 1] ?? ref[idx - gw] ?? ref[idx + gw]
                guard let m = cand,
                      simd_distance(q, m.p) < maxDist,
                      simd_dot(SIMD3(n4.x, n4.y, n4.z), m.n) > 0.65 else { continue }
                pairs.append((q, m))
                center += q
            }

            count = pairs.count
            guard count >= (recovering ? 120 : 90) else { return nil }
            center /= Float(count)

            var A = [[Double]](repeating: [Double](repeating: 0, count: 7), count: 6)
            var err: Float = 0
            for (q, m) in pairs {
                let c = simd_cross(q - center, m.n)
                let J: [Double] = [c.x, c.y, c.z, m.n.x, m.n.y, m.n.z].map(Double.init)
                let r = simd_dot(q - m.p, m.n)
                err += r * r
                // Trọng số Huber giảm ảnh hưởng điểm ngoại lai khi xoay sang góc mới
                let absR = abs(r)
                let wH: Double = absR < 0.0020 ? 1.0 : Double(0.0020 / absR)
                for a in 0..<6 {
                    let wJa = wH * J[a]
                    for b in 0..<6 { A[a][b] += wJa * J[b] }
                    A[a][6] -= wJa * Double(r)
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

        let maxRms: Float = recovering ? 0.0024 : 0.0030
        guard rms < maxRms else { return nil }

        let dAngle = rotationAngle(prevPose, t)
        let dTrans = simd_distance(
            SIMD3(prevPose.columns.3.x, prevPose.columns.3.y, prevPose.columns.3.z),
            SIMD3(t.columns.3.x, t.columns.3.y, t.columns.3.z)
        )
        let maxAngle: Float = recovering ? 0.50 : 0.16
        let maxTrans: Float = recovering ? 0.090 : 0.025
        guard dAngle <= maxAngle && dTrans <= maxTrans else { return nil }

        pose = t
        return rms
    }

    // Cập nhật mốc ICP 3 mm bằng trung bình đa lượt (tối đa 10 lượt) để mốc bám cực sạch và không trôi
    private func fuseICP(_ samples: [Sample]) {
        for s in samples {
            let p4 = pose * SIMD4(s.p, 1), n4 = pose * SIMD4(s.n, 0)
            let p = SIMD3(p4.x, p4.y, p4.z)
            let n = SIMD3(n4.x, n4.y, n4.z)
            let ik = SIMD3<Int32>(Int32(floor(p.x * 333)), Int32(floor(p.y * 333)), Int32(floor(p.z * 333)))
            let cosTheta = max(0.2, -simd_dot(s.n, simd_normalize(s.p)))
            let wAdd = cosTheta * cosTheta

            if let (bk, idx) = icpIndex[ik] {
                if let cur = icpBlocks[bk]?[idx], cur.w < 10.0 && simd_dot(cur.n, n) > 0.70 {
                    let nw = cur.w + wAdd
                    let np = (cur.p * cur.w + p * wAdd) / nw
                    let nn = cur.n * cur.w + n * wAdd
                    let nLen = simd_length(nn)
                    let finalN = nLen > 1e-6 ? nn / nLen : cur.n
                    icpBlocks[bk]?[idx] = ICPPoint(p: np, n: finalN, w: nw)
                }
            } else {
                let bk = SIMD3<Int32>(ik.x >> 3, ik.y >> 3, ik.z >> 3)
                let idx = icpBlocks[bk]?.count ?? 0
                icpBlocks[bk, default: []].append(ICPPoint(p: p, n: n, w: wAdd))
                icpIndex[ik] = (bk, idx)
                icpSum += p
                icpCount += 1
            }
        }
    }

    private func flip(_ p: SIMD3<Float>) -> SIMD3<Float> { SIMD3(p.x, -p.y, -p.z) }

    private func cloud(_ pts: [SIMD3<Float>], _ color: UIColor) -> SCNGeometry? {
        if pts.isEmpty { return nil }
        let src = SCNGeometrySource(vertices: pts.map { SCNVector3($0.x, $0.y, $0.z) })
        let el = SCNGeometryElement(indices: (0..<Int32(pts.count)).map { $0 }, primitiveType: .point)
        el.pointSize = 0.001
        el.minimumPointScreenSpaceRadius = 1
        el.maximumPointScreenSpaceRadius = 3
        let g = SCNGeometry(sources: [src], elements: [el])
        g.firstMaterial?.lightingModel = .constant
        g.firstMaterial?.diffuse.contents = color
        return g
    }

    private func write(_ f: Format, name: String) {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

        if lastMesh.indices.isEmpty {
            lastMesh = mesher.extractMesh(minObs: 5, minAvgWeight: 12, smoothPasses: 2, filterDust: true)
        }
        guard !lastMesh.vertices.isEmpty else {
            DispatchQueue.main.async { self.status = "Chưa có dữ liệu để xuất" }
            return
        }

        if f == .stl || f == .obj {
            let ext = (f == .stl) ? "stl" : "obj"
            let data = (f == .stl) ? TSDFMesher.encodeSTL(lastMesh) : TSDFMesher.encodeOBJ(lastMesh)
            let url = dir.appendingPathComponent("\(name)_\(Int(Date().timeIntervalSince1970)).\(ext)")
            do {
                try data.write(to: url)
                let triCount = lastMesh.indices.count / 3
                DispatchQueue.main.async { self.file = url; self.status = "Đã lưu \(triCount) mặt" }
            } catch {
                DispatchQueue.main.async { self.status = "Lỗi lưu file" }
            }
            return
        }

        let ext: String
        switch f {
        case .plyBinary, .plyText: ext = "ply"
        case .xyz: ext = "xyz"
        case .asc: ext = "asc"
        case .stl, .obj: ext = "obj"
        }

        var data = Data()
        let vCount = lastMesh.vertices.count
        if ext == "ply" {
            let kind = f == .plyBinary ? "binary_little_endian" : "ascii"
            let props = ["x", "y", "z", "nx", "ny", "nz"].map { "property float \($0)\n" }.joined()
            data.append(Data("ply\nformat \(kind) 1.0\nelement vertex \(vCount)\n\(props)end_header\n".utf8))
        }
        var text = ""
        if f != .plyBinary { text.reserveCapacity(vCount * 42) }
        for i in 0..<vCount {
            let p = lastMesh.vertices[i] * 1000
            let n = lastMesh.normals[i]
            if f == .plyBinary {
                for var v in [p.x, p.y, p.z, n.x, n.y, n.z] { withUnsafeBytes(of: &v) { data.append(contentsOf: $0) } }
            } else if f == .plyText {
                text += "\(p.x) \(p.y) \(p.z) \(n.x) \(n.y) \(n.z)\n"
            } else {
                text += "\(p.x) \(p.y) \(p.z)\n"
            }
        }
        if !text.isEmpty { data.append(Data(text.utf8)) }

        let url = dir.appendingPathComponent("\(name)_\(Int(Date().timeIntervalSince1970)).\(ext)")
        do {
            try data.write(to: url)
            DispatchQueue.main.async { self.file = url; self.status = "Đã lưu \(vCount) điểm" }
        } catch {
            DispatchQueue.main.async { self.status = "Lỗi lưu file" }
        }
    }
}
