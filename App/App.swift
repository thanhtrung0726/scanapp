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

enum Format: String, CaseIterable {
    case stl = "STL (Mesh)"
    case obj = "OBJ (Mesh)"
    case plyBinary = "PLY nhị phân (Điểm)"
    case plyText = "PLY chữ (Điểm)"
    case xyz = "XYZ (Điểm)"
    case asc = "ASC (Điểm)"
}

struct Sample { var p: SIMD3<Float>; var n: SIMD3<Float> }

struct ContentView: View {
    @StateObject private var s = Scanner()
    @State private var confirmDelete = false

    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                Color.black
                if s.phase == .finished {
                    SceneView(scene: s.scene, pointOfView: s.inspectEye, options: [.allowsCameraControl])
                } else {
                    CameraPreviewView(session: s.session) { s.volumePressed() }
                        .aspectRatio(3.0 / 4.0, contentMode: .fit)
                    AROverlayView(scene: s.scene, pointOfView: s.arEye)
                        .aspectRatio(3.0 / 4.0, contentMode: .fit)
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
                        .frame(width: 110, alignment: .leading)
                    Slider(value: $s.depth, in: 200...800)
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

final class Scanner: NSObject, ObservableObject, AVCaptureDataOutputSynchronizerDelegate {
    @Published var depth: Float = 450
    @Published var phase: ScanPhase = .idle
    @Published var status = "Đang mở camera..."
    @Published var file: URL?

    let scene = SCNScene()
    let arEye = SCNNode()
    let inspectEye = SCNNode()
    let session = AVCaptureSession()

    private let liveNode = SCNNode()
    private let sparseNode = SCNNode()
    private let denseNode = SCNNode()
    private let modelNode = SCNNode()

    private let videoOutput = AVCaptureVideoDataOutput()
    private let depthOutput = AVCaptureDepthDataOutput()
    private var sync: AVCaptureDataOutputSynchronizer?
    private let queue = DispatchQueue(label: "scan", qos: .userInteractive)
    private let meshQueue = DispatchQueue(label: "mesh", qos: .userInitiated)
    private let motion = CMMotionManager()

    private var surfelMap: [SIMD3<Int32>: Int] = [:]
    private var surfels: [Surfel] = []
    private var surfelSum = SIMD3<Float>()

    private let maxICPPoints = 50000
    private var icpCloud: [Sample] = []
    private var icpKeys = Set<SIMD3<Int32>>()

    private var lastMesh = MeshData()
    private var isUpdatingCloud = false
    private var scanGeneration = 0

    private var pose = matrix_identity_float4x4
    private var lastQuat: simd_quatf?

    private var currentDepthLimit: Float = 450
    private var currentPhase: ScanPhase = .idle
    private var frame = 0

    private let flipMat = simd_float4x4(diagonal: SIMD4<Float>(1, -1, -1, 1))
    private let camFromDev = simd_float3x3(diagonal: SIMD3<Float>(-1, -1, 1))

    override init() {
        super.init()
        scene.background.contents = UIColor.clear

        let ambNode = SCNNode()
        let amb = SCNLight()
        amb.type = .ambient
        amb.intensity = 400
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
        inspectEye.position = SCNVector3(0, 0, 0.35)
        let inspectLight = SCNLight()
        inspectLight.type = .directional
        inspectLight.intensity = 500
        inspectEye.light = inspectLight
        scene.rootNode.addChildNode(inspectEye)

        scene.rootNode.addChildNode(liveNode)
        scene.rootNode.addChildNode(sparseNode)
        scene.rootNode.addChildNode(denseNode)
        scene.rootNode.addChildNode(modelNode)
    }

    func start() {
        AVCaptureDevice.requestAccess(for: .video) { ok in
            if ok { self.queue.async { self.setup() } }
        }
    }

    func setDepth(_ v: Float) { queue.async { self.currentDepthLimit = v } }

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

        videoOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        ]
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

    func volumePressed() {
        switch phase {
        case .idle: startScan()
        case .scanning: stopScan()
        case .finished: break
        }
    }

    private func resetTrackingBuffers() {
        surfelMap.removeAll(keepingCapacity: false)
        surfelMap.reserveCapacity(262144)
        surfels.removeAll(keepingCapacity: false)
        surfels.reserveCapacity(200000)
        surfelSum = SIMD3<Float>()

        icpCloud.removeAll(keepingCapacity: false)
        icpCloud.reserveCapacity(maxICPPoints)
        icpKeys.removeAll(keepingCapacity: false)
        icpKeys.reserveCapacity(65536)

        lastMesh = MeshData()
        isUpdatingCloud = false
        pose = matrix_identity_float4x4
        lastQuat = currentQuat()
    }

    func startScan() {
        guard phase == .idle else { return }
        let chosenDepth = depth
        phase = .scanning
        file = nil

        queue.async {
            self.scanGeneration += 1
            self.currentDepthLimit = chosenDepth
            self.currentPhase = .scanning
            self.resetTrackingBuffers()

            DispatchQueue.main.async {
                self.liveNode.geometry = nil
                self.sparseNode.geometry = nil
                self.denseNode.geometry = nil
                self.modelNode.geometry = nil
                self.modelNode.simdPosition = SIMD3<Float>()
                self.arEye.simdTransform = matrix_identity_float4x4
                self.status = "Đang khởi tạo quét..."
            }
        }
    }

    func stopScan() {
        guard phase == .scanning else { return }
        phase = .finished
        file = nil

        queue.async {
            self.currentPhase = .finished
            let snapSurfels = self.surfels
            let gen = self.scanGeneration
            DispatchQueue.main.async {
                self.liveNode.geometry = nil
                self.sparseNode.geometry = nil
                self.denseNode.geometry = nil
                self.status = "Đang dựng mesh mịn từ \(snapSurfels.count) điểm..."
            }

            self.meshQueue.async {
                let finalMesh = IMLSMesher.reconstruct(from: snapSurfels) { msg in
                    DispatchQueue.main.async { self.status = msg }
                }

                var centerScn = SIMD3<Float>()
                if !finalMesh.vertices.isEmpty {
                    var sum = SIMD3<Float>()
                    for v in finalMesh.vertices { sum += self.flip(v) }
                    centerScn = sum / Float(finalMesh.vertices.count)
                }
                let geo = IMLSMesher.makeSceneGeometry(finalMesh, flip: { self.flip($0) }, offset: -centerScn, alpha: 1.0)
                let triCount = finalMesh.indices.count / 3

                DispatchQueue.main.async {
                    guard self.phase == .finished else { return }
                    self.modelNode.simdPosition = SIMD3<Float>()
                    if let geo { self.modelNode.geometry = geo }
                    self.inspectEye.position = SCNVector3(0, 0, 0.35)
                    self.status = triCount > 0 ? "Hoàn tất: \(triCount) mặt (\(snapSurfels.count) điểm)" : "Chưa thu được bề mặt"
                }

                self.queue.async {
                    if self.scanGeneration == gen {
                        self.lastMesh = finalMesh
                        self.write(.plyBinary, name: "goc")
                    }
                }
            }
        }
    }

    func reset() {
        phase = .idle
        file = nil
        queue.async {
            self.scanGeneration += 1
            self.currentPhase = .idle
            self.resetTrackingBuffers()
            DispatchQueue.main.async {
                self.liveNode.geometry = nil
                self.sparseNode.geometry = nil
                self.denseNode.geometry = nil
                self.modelNode.geometry = nil
                self.modelNode.simdPosition = SIMD3<Float>()
                self.arEye.simdTransform = matrix_identity_float4x4
                self.inspectEye.position = SCNVector3(0, 0, 0.35)
                self.status = "Sẵn sàng quét"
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
        if currentPhase == .finished { return }
        frame += 1

        guard let dData = synchronizedDataCollection.synchronizedData(for: depthOutput) as? AVCaptureSynchronizedDepthData,
              !dData.depthDataWasDropped else { return }

        let data = dData.depthData.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        guard let cal = data.cameraCalibrationData else { return }
        let map = data.depthDataMap
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(map) else { return }

        let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map)
        let row = CVPixelBufferGetBytesPerRow(map)
        let rectifier = LensRectifier(cal: cal, width: w, height: h)
        let yfov = 2.0 * atan(Double(h) / (2.0 * Double(rectifier.fy))) * 180.0 / .pi
        let lo: Float = 0.15
        let hi = currentDepthLimit / 1000.0

        @inline(__always)
        func depthAt(_ x: Int, _ y: Int) -> Float {
            base.advanced(by: y * row).assumingMemoryBound(to: Float32.self)[x]
        }

        // Exact ed2648b edge-preserving Lorentzian bilateral filter + 1-px adaptive normals
        var samples: [Sample] = []
        samples.reserveCapacity(12000)

        for y in stride(from: 2, to: h - 2, by: 2) {
            for x in stride(from: 2, to: w - 2, by: 2) {
                let zc = depthAt(x, y)
                guard zc > lo, zc < hi else { continue }

                var wSum: Float = 0
                var zSum: Float = 0
                for oy in -1...1 {
                    for ox in -1...1 {
                        let zn = depthAt(x + ox, y + oy)
                        if zn > lo && zn < hi {
                            let dz = zn - zc
                            if abs(dz) < 0.012 {
                                let t = dz / 0.006
                                let wt = 1.0 / (1.0 + t * t)
                                wSum += wt
                                zSum += wt * zn
                            }
                        }
                    }
                }
                let z = wSum > 0 ? zSum / wSum : zc
                let p = rectifier.unproject(Float(x), Float(y), z)
                guard abs(p.x) < 0.15, abs(p.y) < 0.15 else { continue }

                let zL = depthAt(x - 1, y), zR = depthAt(x + 1, y)
                let zU = depthAt(x, y - 1), zD = depthAt(x, y + 1)
                let okL = zL > lo && zL < hi && abs(zL - z) < 0.015
                let okR = zR > lo && zR < hi && abs(zR - z) < 0.015
                let okU = zU > lo && zU < hi && abs(zU - z) < 0.015
                let okD = zD > lo && zD < hi && abs(zD - z) < 0.015

                let dxVec: SIMD3<Float>
                if okL && okR {
                    dxVec = rectifier.unproject(Float(x + 1), Float(y), zR) - rectifier.unproject(Float(x - 1), Float(y), zL)
                } else if okR {
                    dxVec = rectifier.unproject(Float(x + 1), Float(y), zR) - p
                } else if okL {
                    dxVec = p - rectifier.unproject(Float(x - 1), Float(y), zL)
                } else {
                    continue
                }

                let dyVec: SIMD3<Float>
                if okU && okD {
                    dyVec = rectifier.unproject(Float(x), Float(y + 1), zD) - rectifier.unproject(Float(x), Float(y - 1), zU)
                } else if okD {
                    dyVec = rectifier.unproject(Float(x), Float(y + 1), zD) - p
                } else if okU {
                    dyVec = p - rectifier.unproject(Float(x), Float(y - 1), zU)
                } else {
                    continue
                }

                let crossVec = simd_cross(dxVec, dyVec)
                let crossLen = simd_length(crossVec)
                guard crossLen > 1e-9 else { continue }
                var n = crossVec / crossLen
                if simd_dot(n, p) > 0 { n = -n }
                if -simd_dot(n, simd_normalize(p)) > 0.20 {
                    samples.append(Sample(p: p, n: n))
                }
            }
        }

        var message = "Xem trước: \(samples.count) điểm"
        if currentPhase == .scanning && samples.count > 200 {
            let qNow = currentQuat()
            if surfels.isEmpty {
                fuse(samples, seedICP: true)
                lastQuat = qNow
                message = "Đang quét: \(surfels.count) điểm"
            } else {
                let pred = predictedPose(qNow: qNow)
                let rotDiff = rotationDiff(pred, pose)
                let rms = align(samples, initPose: pred, prevPose: pose, fx: rectifier.fx, fy: rectifier.fy, cx: rectifier.cx, cy: rectifier.cy, w: w, h: h)
                    ?? (rotDiff > 0.02 ? align(samples, initPose: pose, prevPose: pose, fx: rectifier.fx, fy: rectifier.fy, cx: rectifier.cx, cy: rectifier.cy, w: w, h: h) : nil)

                if let rms {
                    lastQuat = qNow
                    if rms < 0.0022 {
                        fuse(samples, seedICP: false)
                    }
                    message = "Đang quét: \(surfels.count) điểm"
                } else {
                    message = "MẤT BÁM - xoay chậm lại về vị trí cũ"
                }
            }
        }

        let currentEye = flipMat * pose * flipMat

        let updateIdle = (currentPhase == .idle && frame % 3 == 0)
        var liveGeo: SCNGeometry?
        if updateIdle {
            let live: [SIMD3<Float>] = samples.map { flip($0.p) }
            liveGeo = cloud(live, UIColor(red: 0.22, green: 0.85, blue: 0.45, alpha: 0.85), maxRadius: 4)
        }

        // While scanning: show 2-color live point cloud (yellow = sparse, emerald = dense/converged)
        if currentPhase == .scanning && !isUpdatingCloud && frame % 4 == 0 && !surfels.isEmpty {
            isUpdatingCloud = true
            let gen = scanGeneration
            let dispStride = max(1, surfels.count / 90000 + 1)
            var sparsePts: [SIMD3<Float>] = []
            var densePts: [SIMD3<Float>] = []
            let approxCount = surfels.count / dispStride + 16
            sparsePts.reserveCapacity(approxCount)
            densePts.reserveCapacity(approxCount)

            for i in stride(from: 0, to: surfels.count, by: dispStride) {
                let sf = surfels[i]
                let pScn = flip(sf.pos)
                if sf.hits >= 5 {
                    densePts.append(pScn)
                } else {
                    sparsePts.append(pScn)
                }
            }

            meshQueue.async {
                let sGeo = self.cloud(sparsePts, UIColor(red: 1.0, green: 0.78, blue: 0.20, alpha: 0.95), maxRadius: 3.5)
                let dGeo = self.cloud(densePts, UIColor(red: 0.18, green: 0.88, blue: 0.48, alpha: 0.95), maxRadius: 3.5)
                DispatchQueue.main.async {
                    if self.phase == .scanning {
                        self.liveNode.geometry = nil
                        self.sparseNode.geometry = sGeo
                        self.denseNode.geometry = dGeo
                    }
                }
                self.queue.async {
                    self.isUpdatingCloud = false
                }
            }
        }

        let frameCopy = frame
        DispatchQueue.main.async {
            self.arEye.camera?.fieldOfView = CGFloat(yfov)
            self.arEye.simdTransform = currentEye
            if updateIdle {
                self.liveNode.geometry = liveGeo
            }
            if frameCopy % 3 == 0 {
                self.status = message
            }
        }
    }

    private func rotationDiff(_ a: simd_float4x4, _ b: simd_float4x4) -> Float {
        simd_length(SIMD3(
            a.columns.0.x - b.columns.0.x,
            a.columns.0.y - b.columns.0.y,
            a.columns.0.z - b.columns.0.z
        ))
    }

    private func rotationAngle(_ a: simd_float4x4, _ b: simd_float4x4) -> Float {
        let trace = a.columns.0.x * b.columns.0.x + a.columns.0.y * b.columns.0.y + a.columns.0.z * b.columns.0.z
                  + a.columns.1.x * b.columns.1.x + a.columns.1.y * b.columns.1.y + a.columns.1.z * b.columns.1.z
                  + a.columns.2.x * b.columns.2.x + a.columns.2.y * b.columns.2.y + a.columns.2.z * b.columns.2.z
        return acos(max(-1.0, min(1.0, (trace - 1.0) * 0.5)))
    }

    private func predictedPose(qNow: simd_quatf?) -> simd_float4x4 {
        guard let q0 = lastQuat, let q1 = qNow, !surfels.isEmpty else { return pose }
        let rDevDelta = simd_float3x3(q0.inverse * q1)
        let rCamDelta = camFromDev * rDevDelta * camFromDev
        let rOld = simd_float3x3(
            SIMD3(pose.columns.0.x, pose.columns.0.y, pose.columns.0.z),
            SIMD3(pose.columns.1.x, pose.columns.1.y, pose.columns.1.z),
            SIMD3(pose.columns.2.x, pose.columns.2.y, pose.columns.2.z)
        )
        let rNew = rOld * rCamDelta
        let cWorld = surfelSum / Float(surfels.count)
        let cCam4 = pose.inverse * SIMD4(cWorld, 1)
        let tNew = cWorld - rNew * SIMD3(cCam4.x, cCam4.y, cCam4.z)
        return simd_float4x4(
            SIMD4(rNew.columns.0, 0),
            SIMD4(rNew.columns.1, 0),
            SIMD4(rNew.columns.2, 0),
            SIMD4(tNew, 1)
        )
    }

    // Finer w/3 x h/3 grid, 10-iteration 3-stage coarse-to-fine Huber Point-to-Plane ICP
    private func align(_ samples: [Sample],
                       initPose: simd_float4x4,
                       prevPose: simd_float4x4,
                       fx: Float, fy: Float, cx: Float, cy: Float, w: Int, h: Int) -> Float? {
        let gw = w / 3, gh = h / 3
        var ref = [Sample?](repeating: nil, count: gw * gh)
        var zbuf = [Float](repeating: .greatestFiniteMagnitude, count: gw * gh)

        func projectRef(using camPose: simd_float4x4) {
            for i in 0..<ref.count { ref[i] = nil; zbuf[i] = .greatestFiniteMagnitude }
            let toCam = camPose.inverse
            for m in icpCloud {
                let q = toCam * SIMD4(m.p, 1)
                guard q.z > 0.05 else { continue }
                let u = Int((q.x * fx / q.z + cx) / 3), v = Int((q.y * fy / q.z + cy) / 3)
                guard u >= 0 && v >= 0 && u < gw && v < gh else { continue }
                let i = v * gw + u
                if q.z < zbuf[i] { zbuf[i] = q.z; ref[i] = m }
            }
        }

        var t = initPose
        var rms: Float = 1
        var count = 0
        let huberDelta: Float = 0.0020

        for iter in 0..<10 {
            if iter == 0 || iter == 3 || iter == 6 { projectRef(using: t) }
            let toCam = t.inverse
            let maxDist: Float = iter < 3 ? 0.025 : (iter < 6 ? 0.012 : 0.006)

            var center = SIMD3<Float>(), pairs: [(SIMD3<Float>, Sample)] = []
            for j in stride(from: 0, to: samples.count, by: 4) {
                let q4 = t * SIMD4(samples[j].p, 1), n4 = t * SIMD4(samples[j].n, 0)
                let q = SIMD3(q4.x, q4.y, q4.z)
                let qc = toCam * SIMD4(q, 1)
                guard qc.z > 0.05 else { continue }
                let u = Int((qc.x * fx / qc.z + cx) / 3), v = Int((qc.y * fy / qc.z + cy) / 3)
                guard u >= 0 && v >= 0 && u < gw && v < gh else { continue }
                guard let m = ref[v * gw + u],
                      simd_distance(q, m.p) < maxDist,
                      simd_dot(SIMD3(n4.x, n4.y, n4.z), m.n) > 0.68 else { continue }
                pairs.append((q, m))
                center += q
            }
            count = pairs.count
            guard count > 100 else { return nil }
            center /= Float(count)

            var A = [[Double]](repeating: [Double](repeating: 0, count: 7), count: 6)
            var err: Float = 0
            for (q, m) in pairs {
                let c = simd_cross(q - center, m.n)
                let J: [Double] = [Double(c.x), Double(c.y), Double(c.z), Double(m.n.x), Double(m.n.y), Double(m.n.z)]
                let r = simd_dot(q - m.p, m.n)
                err += r * r
                let absR = abs(r)
                let wH = Double(absR <= huberDelta ? 1.0 : huberDelta / absR)
                for a in 0..<6 {
                    let wJ = wH * J[a]
                    for b in 0..<6 { A[a][b] += wJ * J[b] }
                    A[a][6] -= wJ * Double(r)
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

        guard rms < 0.0025 else { return nil }
        let dAngle = rotationAngle(prevPose, t)
        let dTrans = simd_distance(
            SIMD3(prevPose.columns.3.x, prevPose.columns.3.y, prevPose.columns.3.z),
            SIMD3(t.columns.3.x, t.columns.3.y, t.columns.3.z)
        )
        guard dAngle <= 0.14 && dTrans <= 0.025 else { return nil }

        pose = t
        return rms
    }

    // Normal-merged 1.0 mm surfel accumulation: merges overlapping scans into 1 single sharp surface sheet
    private func fuse(_ samples: [Sample], seedICP: Bool) {
        for s in samples {
            let p4 = pose * SIMD4(s.p, 1), n4 = pose * SIMD4(s.n, 0)
            let p = SIMD3(p4.x, p4.y, p4.z)
            let n = SIMD3(n4.x, n4.y, n4.z)
            let cosTheta = max(0.0, -simd_dot(s.n, simd_normalize(s.p)))
            let w = max(Float(0.15), cosTheta * cosTheta)

            let k0 = SIMD3<Int32>(Int32(floor(p.x * 1000)), Int32(floor(p.y * 1000)), Int32(floor(p.z * 1000)))
            let dn = SIMD3<Int32>(Int32(round(n.x)), Int32(round(n.y)), Int32(round(n.z)))

            var matchedIdx = -1
            for candKey in [k0, k0 &+ dn, k0 &- dn] {
                if let idx = surfelMap[candKey] {
                    let ex = surfels[idx]
                    let exN = ex.nrm
                    if simd_dot(n, exN) > 0.75 && abs(simd_dot(p - ex.pos, exN)) < 0.0014 {
                        matchedIdx = idx
                        break
                    }
                }
            }

            if matchedIdx >= 0 {
                if surfels[matchedIdx].hits < 60 {
                    let oldPos = surfels[matchedIdx].pos
                    surfels[matchedIdx].sumP += p * w
                    surfels[matchedIdx].sumN += n * w
                    surfels[matchedIdx].sumW += w
                    surfels[matchedIdx].hits += 1
                    let newPos = surfels[matchedIdx].pos
                    surfelSum += (newPos - oldPos)

                    if surfels[matchedIdx].hits == 3 && icpCloud.count < maxICPPoints {
                        let ik = SIMD3<Int32>(Int32(floor(newPos.x * 400)), Int32(floor(newPos.y * 400)), Int32(floor(newPos.z * 400)))
                        if icpKeys.insert(ik).inserted {
                            icpCloud.append(Sample(p: newPos, n: surfels[matchedIdx].nrm))
                        }
                    }
                }
            } else {
                let newIdx = surfels.count
                surfelMap[k0] = newIdx
                surfels.append(Surfel(sumP: p * w, sumN: n * w, sumW: w, hits: 1))
                surfelSum += p

                if seedICP && icpCloud.count < maxICPPoints {
                    let ik = SIMD3<Int32>(Int32(floor(p.x * 400)), Int32(floor(p.y * 400)), Int32(floor(p.z * 400)))
                    if icpKeys.insert(ik).inserted {
                        icpCloud.append(Sample(p: p, n: n))
                    }
                }
            }
        }
    }

    private func flip(_ p: SIMD3<Float>) -> SIMD3<Float> { SIMD3(p.x, -p.y, -p.z) }

    private func cloud(_ pts: [SIMD3<Float>], _ color: UIColor, maxRadius: CGFloat) -> SCNGeometry? {
        if pts.isEmpty { return nil }
        let src = SCNGeometrySource(vertices: pts.map { SCNVector3($0.x, $0.y, $0.z) })
        let el = SCNGeometryElement(indices: (0..<Int32(pts.count)).map { $0 }, primitiveType: .point)
        el.pointSize = 0.001
        el.minimumPointScreenSpaceRadius = 1
        el.maximumPointScreenSpaceRadius = maxRadius
        let g = SCNGeometry(sources: [src], elements: [el])
        g.firstMaterial?.lightingModel = .constant
        g.firstMaterial?.diffuse.contents = color
        return g
    }

    private func write(_ f: Format, name: String) {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

        if f == .stl || f == .obj {
            if lastMesh.indices.isEmpty {
                lastMesh = IMLSMesher.reconstruct(from: surfels)
            }
            guard !lastMesh.indices.isEmpty else {
                DispatchQueue.main.async { self.status = "Chưa có mesh để xuất" }
                return
            }
            let ext = (f == .stl) ? "stl" : "obj"
            let data = (f == .stl) ? IMLSMesher.encodeSTL(lastMesh) : IMLSMesher.encodeOBJ(lastMesh)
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

        guard !surfels.isEmpty else { return }
        let ext: String
        let out: (data: Data, count: Int)
        switch f {
        case .plyBinary:
            ext = "ply"
            out = IMLSMesher.encodeSurfelsPLY(surfels, binary: true)
        case .plyText:
            ext = "ply"
            out = IMLSMesher.encodeSurfelsPLY(surfels, binary: false)
        case .xyz:
            ext = "xyz"
            out = IMLSMesher.encodeSurfelsText(surfels)
        case .asc:
            ext = "asc"
            out = IMLSMesher.encodeSurfelsText(surfels)
        case .stl, .obj:
            return
        }

        let url = dir.appendingPathComponent("\(name)_\(Int(Date().timeIntervalSince1970)).\(ext)")
        do {
            try out.data.write(to: url)
            DispatchQueue.main.async { self.file = url; self.status = "Đã lưu \(out.count) điểm" }
        } catch {
            DispatchQueue.main.async { self.status = "Lỗi lưu file" }
        }
    }
}
