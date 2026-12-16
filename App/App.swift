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

final class Scanner: NSObject, ObservableObject, AVCaptureDepthDataOutputDelegate {
    @Published var depth: Float = 450
    @Published var phase: ScanPhase = .idle
    @Published var status = "Đang mở camera..."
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

    // Ring-buffered 2.5mm ICP reference cloud (60,000 slots -> unlimited 360-deg scanning, zero rehash lag)
    private let maxICPPoints = 60000
    private var icpCloud: [Sample] = []
    private var icpCounts: [Float] = []
    private var icpKeysRing: [SIMD3<Int32>] = []
    private var icpIndexMap: [SIMD3<Int32>: Int] = [:]
    private var icpCursor = 0
    private var icpSum = SIMD3<Float>()

    private var pose = matrix_identity_float4x4
    private var lastIntegratedPose = matrix_identity_float4x4
    private var integratedFrames = 0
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
        amb.intensity = 380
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

    private func resetTrackingBuffers() {
        icpCloud.removeAll(keepingCapacity: false)
        icpCounts.removeAll(keepingCapacity: false)
        icpKeysRing.removeAll(keepingCapacity: false)
        icpIndexMap.removeAll(keepingCapacity: false)
        icpCloud.reserveCapacity(maxICPPoints)
        icpCounts.reserveCapacity(maxICPPoints)
        icpKeysRing.reserveCapacity(maxICPPoints)
        icpIndexMap.reserveCapacity(65536)
        icpCursor = 0
        icpSum = SIMD3<Float>()
        pose = matrix_identity_float4x4
        lastIntegratedPose = matrix_identity_float4x4
        integratedFrames = 0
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
            self.mesher.reset()
            self.lastMesh = MeshData()
            self.isMeshing = false
            self.resetTrackingBuffers()

            DispatchQueue.main.async {
                self.liveNode.geometry = nil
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
            let snap = self.mesher.makeSnapshot(downsample: 1)
            let gen = self.scanGeneration
            DispatchQueue.main.async {
                self.liveNode.geometry = nil
                self.status = "Đang dựng mesh 1.2 mm..."
            }

            self.meshQueue.async {
                let finalMesh = snap.map {
                    TSDFMesher.extractMesh(from: $0, useQEF: true, minWeight: 12, smoothPasses: 2)
                } ?? MeshData()

                var centerScn = SIMD3<Float>()
                if !finalMesh.vertices.isEmpty {
                    var sum = SIMD3<Float>()
                    for v in finalMesh.vertices { sum += self.flip(v) }
                    centerScn = sum / Float(finalMesh.vertices.count)
                }
                let geo = TSDFMesher.makeSceneGeometry(
                    finalMesh,
                    flip: { self.flip($0) },
                    offset: -centerScn,
                    alpha: 1.0,
                    splitCreases: true
                )
                let triCount = finalMesh.indices.count / 3

                DispatchQueue.main.async {
                    self.modelNode.simdPosition = SIMD3<Float>()
                    if let geo { self.modelNode.geometry = geo }
                    self.inspectEye.position = SCNVector3(0, 0, 0.35)
                    self.status = triCount > 0 ? "Hoàn tất: \(triCount) mặt" : "Chưa thu được bề mặt"
                }

                self.queue.async {
                    if self.scanGeneration == gen {
                        self.lastMesh = finalMesh
                    }
                    self.write(.plyBinary, name: "goc")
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
            self.mesher.reset()
            self.lastMesh = MeshData()
            self.isMeshing = false
            self.resetTrackingBuffers()
            DispatchQueue.main.async {
                self.liveNode.geometry = nil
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
        let hi = currentDepthLimit / 1000.0

        @inline(__always)
        func depthAt(_ x: Int, _ y: Int) -> Float {
            base.advanced(by: y * row).assumingMemoryBound(to: Float32.self)[x]
        }

        @inline(__always)
        func point(_ x: Int, _ y: Int, _ z: Float) -> SIMD3<Float> {
            SIMD3((Float(x) - cx) * z / fx, (Float(y) - cy) * z / fy, z)
        }

        var samples: [Sample] = []
        samples.reserveCapacity(14000)

        for y in stride(from: 2, to: h - 2, by: 2) {
            for x in stride(from: 2, to: w - 2, by: 2) {
                let zc = depthAt(x, y)
                guard zc > lo, zc < hi else { continue }

                let n1 = depthAt(x - 1, y), n2 = depthAt(x + 1, y)
                let n3 = depthAt(x, y - 1), n4 = depthAt(x, y + 1)
                var nearCnt = 0
                var zSum = zc
                var zCnt: Float = 1
                for zn in [n1, n2, n3, n4] {
                    if zn > lo && zn < hi {
                        let dz = abs(zn - zc)
                        if dz < 0.008 {
                            nearCnt += 1
                            if dz < 0.0012 { zSum += zn; zCnt += 1 }
                        }
                    }
                }
                guard nearCnt >= 2 else { continue }
                let z = zSum / zCnt

                let p = point(x, y, z)
                guard abs(p.x) < 0.135, abs(p.y) < 0.135 else { continue }

                let zL = depthAt(x - 2, y), zR = depthAt(x + 2, y)
                let zU = depthAt(x, y - 2), zD = depthAt(x, y + 2)
                let okL = zL > lo && zL < hi && abs(zL - z) < 0.012
                let okR = zR > lo && zR < hi && abs(zR - z) < 0.012
                let okU = zU > lo && zU < hi && abs(zU - z) < 0.012
                let okD = zD > lo && zD < hi && abs(zD - z) < 0.012

                let dxVec: SIMD3<Float>
                if okL && okR {
                    dxVec = point(x + 2, y, zR) - point(x - 2, y, zL)
                } else if okR {
                    dxVec = point(x + 2, y, zR) - p
                } else if okL {
                    dxVec = p - point(x - 2, y, zL)
                } else {
                    continue
                }

                let dyVec: SIMD3<Float>
                if okU && okD {
                    dyVec = point(x, y + 2, zD) - point(x, y - 2, zU)
                } else if okD {
                    dyVec = point(x, y + 2, zD) - p
                } else if okU {
                    dyVec = p - point(x, y - 2, zU)
                } else {
                    continue
                }

                let crossVec = simd_cross(dxVec, dyVec)
                let crossLen = simd_length(crossVec)
                guard crossLen > 1e-9 else { continue }
                var n = crossVec / crossLen
                if simd_dot(n, p) > 0 { n = -n }
                if -simd_dot(n, simd_normalize(p)) > 0.25 {
                    samples.append(Sample(p: p, n: n))
                }
            }
        }

        var message = "Xem trước: \(samples.count) điểm"
        if currentPhase == .scanning && samples.count > 200 {
            let qNow = currentQuat()
            if icpCloud.isEmpty {
                fuseICP(samples)
                mesher.integrate(samples: samples, pose: pose)
                lastIntegratedPose = pose
                integratedFrames = 1
                lastQuat = qNow
                message = "Đang quét..."
            } else {
                let pred = predictedPose(qNow: qNow)
                let rotDiff = rotationDiff(pred, pose)
                let rms = align(samples, initPose: pred, prevPose: pose, fx: fx, fy: fy, cx: cx, cy: cy, w: w, h: h)
                    ?? (rotDiff > 0.02 ? align(samples, initPose: pose, prevPose: pose, fx: fx, fy: fy, cx: cx, cy: cy, w: w, h: h) : nil)

                if let rms {
                    lastQuat = qNow
                    if rms < 0.0025 { fuseICP(samples) }

                    let transDelta = simd_distance(
                        SIMD3(lastIntegratedPose.columns.3.x, lastIntegratedPose.columns.3.y, lastIntegratedPose.columns.3.z),
                        SIMD3(pose.columns.3.x, pose.columns.3.y, pose.columns.3.z)
                    )
                    let isKeyframe = integratedFrames < 6
                        || rotationAngle(lastIntegratedPose, pose) >= 0.009
                        || transDelta >= 0.0012

                    if isKeyframe && rms < 0.0022 {
                        mesher.integrate(samples: samples, pose: pose)
                        lastIntegratedPose = pose
                        integratedFrames += 1
                    }
                    message = "Quét: \(lastMesh.indices.count / 3) mặt"
                } else {
                    message = "MẤT BÁM - xoay chậm lại về vị trí cũ"
                }
            }
        }

        let currentEye = flipMat * pose * flipMat

        let updateLive = (currentPhase == .idle && frame % 3 == 0)
        var liveGeo: SCNGeometry?
        if updateLive {
            let live: [SIMD3<Float>] = samples.map { flip($0.p) }
            liveGeo = cloud(live, UIColor(red: 0.22, green: 0.85, blue: 0.45, alpha: 0.85))
        }

        if currentPhase == .scanning && !isMeshing && frame % 6 == 0,
           let snap = mesher.makeSnapshot(downsample: 2) {
            isMeshing = true
            let gen = scanGeneration
            meshQueue.async {
                let mesh = TSDFMesher.extractMesh(from: snap, useQEF: false, minWeight: 12, smoothPasses: 1)
                let geo = TSDFMesher.makeSceneGeometry(mesh, flip: { self.flip($0) }, alpha: 0.90, splitCreases: false)
                DispatchQueue.main.async {
                    self.liveNode.geometry = nil
                    if let geo { self.modelNode.geometry = geo }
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
        DispatchQueue.main.async {
            self.arEye.camera?.fieldOfView = CGFloat(yfov)
            self.arEye.simdTransform = currentEye
            if updateLive {
                self.liveNode.geometry = liveGeo
                self.status = message
            } else if frameCopy % 3 == 0 {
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
        guard let q0 = lastQuat, let q1 = qNow, !icpCloud.isEmpty else { return pose }
        let rDevDelta = simd_float3x3(q0.inverse * q1)
        let rCamDelta = camFromDev * rDevDelta * camFromDev
        let rOld = simd_float3x3(
            SIMD3(pose.columns.0.x, pose.columns.0.y, pose.columns.0.z),
            SIMD3(pose.columns.1.x, pose.columns.1.y, pose.columns.1.z),
            SIMD3(pose.columns.2.x, pose.columns.2.y, pose.columns.2.z)
        )
        let rNew = rOld * rCamDelta
        let cWorld = icpSum / Float(icpCloud.count)
        let cCam4 = pose.inverse * SIMD4(cWorld, 1)
        let tNew = cWorld - rNew * SIMD3(cCam4.x, cCam4.y, cCam4.z)
        return simd_float4x4(
            SIMD4(rNew.columns.0, 0),
            SIMD4(rNew.columns.1, 0),
            SIMD4(rNew.columns.2, 0),
            SIMD4(tNew, 1)
        )
    }

    // Back-face culled, Huber-weighted coarse-to-fine Point-to-Plane ICP + step clamping
    private func align(_ samples: [Sample],
                       initPose: simd_float4x4,
                       prevPose: simd_float4x4,
                       fx: Float, fy: Float, cx: Float, cy: Float, w: Int, h: Int) -> Float? {
        let gw = w / 4, gh = h / 4
        var ref = [Sample?](repeating: nil, count: gw * gh)
        var zbuf = [Float](repeating: .greatestFiniteMagnitude, count: gw * gh)

        func projectRef(using camPose: simd_float4x4) {
            for i in 0..<ref.count { ref[i] = nil; zbuf[i] = .greatestFiniteMagnitude }
            let toCam = camPose.inverse
            let camFwd = SIMD3<Float>(camPose.columns.2.x, camPose.columns.2.y, camPose.columns.2.z)
            for m in icpCloud {
                guard simd_dot(camFwd, m.n) < 0.08 else { continue }
                let q = toCam * SIMD4(m.p, 1)
                guard q.z > 0.05 else { continue }
                let u = Int((q.x * fx / q.z + cx) / 4), v = Int((q.y * fy / q.z + cy) / 4)
                guard u >= 0 && v >= 0 && u < gw && v < gh else { continue }
                let i = v * gw + u
                if q.z < zbuf[i] { zbuf[i] = q.z; ref[i] = m }
            }
        }

        var t = initPose
        var rms: Float = 1
        var count = 0
        let huberDelta: Float = 0.0025

        for iter in 0..<8 {
            if iter == 0 || iter == 4 { projectRef(using: t) }
            let toCam = t.inverse
            let maxDist: Float = iter < 3 ? 0.030 : 0.010

            var center = SIMD3<Float>(), pairs: [(SIMD3<Float>, Sample)] = []
            for j in stride(from: 0, to: samples.count, by: 4) {
                let q4 = t * SIMD4(samples[j].p, 1), n4 = t * SIMD4(samples[j].n, 0)
                let q = SIMD3(q4.x, q4.y, q4.z)
                let qc = toCam * SIMD4(q, 1)
                guard qc.z > 0.05 else { continue }
                let u = Int((qc.x * fx / qc.z + cx) / 4), v = Int((qc.y * fy / qc.z + cy) / 4)
                guard u >= 0 && v >= 0 && u < gw && v < gh else { continue }
                guard let m = ref[v * gw + u],
                      simd_distance(q, m.p) < maxDist,
                      simd_dot(SIMD3(n4.x, n4.y, n4.z), m.n) > 0.65 else { continue }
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

        guard rms < 0.003 else { return nil }
        let dAngle = rotationAngle(prevPose, t)
        let dTrans = simd_distance(
            SIMD3(prevPose.columns.3.x, prevPose.columns.3.y, prevPose.columns.3.z),
            SIMD3(t.columns.3.x, t.columns.3.y, t.columns.3.z)
        )
        guard dAngle <= 0.18 && dTrans <= 0.025 else { return nil }

        pose = t
        return rms
    }

    private func fuseICP(_ samples: [Sample]) {
        for s in samples {
            let p4 = pose * SIMD4(s.p, 1), n4 = pose * SIMD4(s.n, 0)
            let p = SIMD3(p4.x, p4.y, p4.z)
            let n = SIMD3(n4.x, n4.y, n4.z)
            let ik = SIMD3<Int32>(Int32(floor(p.x * 400)), Int32(floor(p.y * 400)), Int32(floor(p.z * 400)))
            if let idx = icpIndexMap[ik] {
                let c = icpCounts[idx]
                if c < 15 {
                    let oldP = icpCloud[idx].p
                    let newC = c + 1
                    let newP = (oldP * c + p) / newC
                    let newN = simd_normalize(icpCloud[idx].n * c + n)
                    icpCloud[idx] = Sample(p: newP, n: newN)
                    icpCounts[idx] = newC
                    icpSum += (newP - oldP)
                }
            } else if icpCloud.count < maxICPPoints {
                icpIndexMap[ik] = icpCloud.count
                icpCloud.append(Sample(p: p, n: n))
                icpCounts.append(1)
                icpKeysRing.append(ik)
                icpSum += p
            } else {
                let oldKey = icpKeysRing[icpCursor]
                icpIndexMap.removeValue(forKey: oldKey)
                icpSum -= icpCloud[icpCursor].p
                icpCloud[icpCursor] = Sample(p: p, n: n)
                icpCounts[icpCursor] = 1
                icpKeysRing[icpCursor] = ik
                icpIndexMap[ik] = icpCursor
                icpSum += p
                icpCursor = (icpCursor + 1) % maxICPPoints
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
        el.maximumPointScreenSpaceRadius = 4
        let g = SCNGeometry(sources: [src], elements: [el])
        g.firstMaterial?.lightingModel = .constant
        g.firstMaterial?.diffuse.contents = color
        return g
    }

    private func write(_ f: Format, name: String) {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        if lastMesh.vertices.isEmpty {
            lastMesh = mesher.extractMesh(useQEF: true, minWeight: 12, smoothPasses: 2)
        }
        guard !lastMesh.vertices.isEmpty else {
            DispatchQueue.main.async { self.status = "Chưa có dữ liệu để xuất" }
            return
        }

        let ext: String
        let data: Data
        switch f {
        case .stl:
            ext = "stl"
            data = TSDFMesher.encodeSTL(lastMesh)
        case .obj:
            ext = "obj"
            data = TSDFMesher.encodeOBJ(lastMesh)
        case .plyBinary:
            ext = "ply"
            data = TSDFMesher.encodePLY(lastMesh, binary: true)
        case .plyText:
            ext = "ply"
            data = TSDFMesher.encodePLY(lastMesh, binary: false)
        case .xyz:
            ext = "xyz"
            data = TSDFMesher.encodeTextCloud(lastMesh)
        case .asc:
            ext = "asc"
            data = TSDFMesher.encodeTextCloud(lastMesh)
        }

        let url = dir.appendingPathComponent("\(name)_\(Int(Date().timeIntervalSince1970)).\(ext)")
        do {
            try data.write(to: url)
            let count = (f == .stl || f == .obj) ? (lastMesh.indices.count / 3) : lastMesh.vertices.count
            let unit = (f == .stl || f == .obj) ? "mặt" : "điểm"
            DispatchQueue.main.async { self.file = url; self.status = "Đã lưu \(count) \(unit)" }
        } catch {
            DispatchQueue.main.async { self.status = "Lỗi lưu file" }
        }
    }
}
