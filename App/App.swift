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
    case scanningCoarse
    case coarseReady
    case scanningFine
    case finished
}

enum ScanAlert: Equatable {
    case none
    case tooFar(Int)
    case rebalanced
    case waitingRelock
}

struct ContentView: View {
    @StateObject private var s = Scanner()
    @State private var confirmDelete = false

    var body: some View {
        VStack(spacing: 10) {
            ZStack(alignment: .top) {
                Color.black
                if s.phase == .coarseReady || s.phase == .finished {
                    SceneView(scene: s.scene, pointOfView: s.inspectEye, options: [.allowsCameraControl])
                } else {
                    CameraPreviewView(session: s.session) { s.volumePressed() }
                        .aspectRatio(3.0 / 4.0, contentMode: .fit)
                    AROverlayView(scene: s.scene, pointOfView: s.arEye)
                        .aspectRatio(3.0 / 4.0, contentMode: .fit)
                }

                if s.phase == .scanningCoarse || s.phase == .scanningFine {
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
                    case .rebalanced:
                        Text("Mất bám — xoay vùng có chấm vàng vào khung để tự khớp lại")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Color.teal.opacity(0.92))
                            .cornerRadius(10)
                            .padding(.top, 12)
                    case .waitingRelock:
                        Text("Xoay vùng có chấm vàng vào khung (≤ 400 mm) để tự khớp Lần 2")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Color.green.opacity(0.88))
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
                    Slider(value: $s.depth, in: 200...800, step: 10)
                }
                .padding(.horizontal)

                Button("Quét Lần 1 (Quét Thô)") { s.startCoarseScan() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

            case .scanningCoarse:
                Button("Xong Lần 1") { s.finishCoarseScan() }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.large)

            case .coarseReady:
                Button("Quét Lần 2 (Quét Mịn & Sửa Đè)") { s.startFineScan() }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .controlSize(.large)

                HStack(spacing: 20) {
                    Menu("Xuất bản thô") {
                        ForEach(Format.allCases, id: \.self) { f in
                            Button(f.rawValue) { s.export(f) }
                        }
                    }
                    .buttonStyle(.bordered)

                    Button("Xóa", role: .destructive) { confirmDelete = true }
                        .buttonStyle(.bordered)
                }
                if let url = s.file {
                    ShareLink("Gửi \(url.lastPathComponent)", item: url)
                }

            case .scanningFine:
                Button("Hoàn Tất & Ghép") { s.finishFineScan() }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.large)

            case .finished:
                HStack(spacing: 12) {
                    Button("Quét Bồi Mịn") { s.resumeFineScan() }
                        .buttonStyle(.bordered)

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

final class Scanner: NSObject, ObservableObject, AVCaptureDepthDataOutputDelegate {
    @Published var depth: Float = 450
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
    private let markerNode = SCNNode()
    private let depthOutput = AVCaptureDepthDataOutput()
    private let queue = DispatchQueue(label: "scan", qos: .userInteractive)
    private let meshQueue = DispatchQueue(label: "mesh", qos: .userInitiated)
    private let motion = CMMotionManager()

    private let mesher = TSDFMesher()
    private let markerTracker = AutoMarkerTracker()
    private var lastMesh = MeshData()
    private var isMeshing = false
    private var scanGeneration = 0

    // Mốc ICP 3 mm phẳng liên tiếp (tối đa 90,000 điểm bất biến như efd34a0)
    private let maxICPPoints = 90000
    private var icpCloud: [Sample] = []
    private var icpKeys = Set<SIMD3<Int32>>()
    private var icpSum = SIMD3<Float>()

    private var pose = matrix_identity_float4x4
    private var lastQuat: simd_quatf?
    private var homeFrontCentroid = SIMD3<Float>(0, 0, 0.30)
    private var anchorQuat: simd_quatf?
    private var lastGoodPose = matrix_identity_float4x4
    private var lastGoodQuat: simd_quatf?
    private var lostFrames = 0
    private var isRelocking = false
    private var relockWarmup = 0
    private var currentDepthLimit: Float = 450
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
        scene.rootNode.addChildNode(markerNode)
    }

    func start() {
        AVCaptureDevice.requestAccess(for: .video) { ok in
            if ok { self.queue.async { self.setup() } }
        }
    }

    func setDepth(_ v: Float) {
        let clamped = min(800, max(200, v))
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
        case .idle: startCoarseScan()
        case .scanningCoarse: finishCoarseScan()
        case .scanningFine: finishFineScan()
        case .coarseReady, .finished: break
        }
    }

    func startCoarseScan() {
        guard phase == .idle else { return }
        let chosenDepth = min(800, max(200, depth))
        phase = .scanningCoarse
        alert = .none
        file = nil

        queue.async {
            self.scanGeneration += 1
            self.currentDepthLimit = chosenDepth
            self.currentPhase = .scanningCoarse
            self.icpCloud = []
            self.icpCloud.reserveCapacity(self.maxICPPoints)
            self.icpKeys = []
            self.icpKeys.reserveCapacity(90000)
            self.icpSum = SIMD3<Float>()
            self.mesher.configureCoarse()
            self.markerTracker.reset()
            self.lastMesh = MeshData()
            self.isMeshing = false
            self.pose = matrix_identity_float4x4
            self.lastQuat = self.currentQuat()
            self.homeFrontCentroid = SIMD3<Float>(0, 0, 0.30)
            self.anchorQuat = nil
            self.lastGoodPose = matrix_identity_float4x4
            self.lastGoodQuat = self.lastQuat
            self.lostFrames = 0
            self.isRelocking = false
            self.relockWarmup = 0

            DispatchQueue.main.async {
                self.liveNode.geometry = nil
                self.modelNode.geometry = nil
                self.markerNode.geometry = nil
                self.arEye.simdTransform = matrix_identity_float4x4
                self.alert = .none
                self.status = "Lần 1 (Quét Thô): xoay đều quanh vật thể..."
            }
        }
    }

    func finishCoarseScan() {
        guard phase == .scanningCoarse else { return }
        phase = .coarseReady
        alert = .none
        file = nil

        queue.async {
            self.currentPhase = .coarseReady
            let snap = self.mesher.makeSnapshot()
            let markerWorld = self.markerTracker.worldPositions()
            let gen = self.scanGeneration
            DispatchQueue.main.async {
                self.liveNode.geometry = nil
                self.alert = .none
                self.status = "Đang dựng mô hình thô Lần 1..."
            }

            self.meshQueue.async {
                let coarseMesh = snap.map {
                    TSDFMesher.extractMesh(from: $0, minWeight: 12, smoothPasses: 2, filterDust: true)
                } ?? MeshData()
                var centerScn = SIMD3<Float>()
                if !coarseMesh.vertices.isEmpty {
                    var sum = SIMD3<Float>()
                    for v in coarseMesh.vertices { sum += self.flip(v) }
                    centerScn = sum / Float(coarseMesh.vertices.count)
                }
                let geo = TSDFMesher.makeSceneGeometry(coarseMesh, flip: { self.flip($0) }, offset: -centerScn, alpha: 1.0)
                let markerGeo = self.markerCloud(markerWorld.map { self.flip($0) - centerScn })
                let triCount = coarseMesh.indices.count / 3
                let vertCount = coarseMesh.vertices.count
                DispatchQueue.main.async {
                    guard self.phase == .coarseReady else { return }
                    if let geo { self.modelNode.geometry = geo }
                    self.markerNode.geometry = markerGeo
                    self.inspectEye.position = SCNVector3(0, 0, 0.35)
                    self.status = triCount > 0
                        ? "Xong Lần 1: \(triCount) mặt (\(vertCount) điểm) · \(markerWorld.count) marker vàng"
                        : "Chưa thu được đủ điểm Lần 1 — hãy Xóa và quét lại"
                }
                self.queue.async {
                    if self.scanGeneration == gen {
                        self.lastMesh = coarseMesh
                    }
                }
            }
        }
    }

    func startFineScan() {
        guard phase == .coarseReady else { return }
        phase = .scanningFine
        alert = .waitingRelock
        file = nil

        queue.async {
            self.scanGeneration += 1
            let gen = self.scanGeneration
            self.currentPhase = .scanningFine
            self.isMeshing = true
            DispatchQueue.main.async {
                self.liveNode.geometry = nil
                self.alert = .waitingRelock
                self.status = "Đang chuẩn bị lưới mịn & giữ khung Lần 1..."
            }

            let seeded = self.mesher.prepareFineFromCoarse()
            let markerWorld = self.markerTracker.worldPositions()
            self.pose = matrix_identity_float4x4
            self.lastQuat = self.currentQuat()
            self.lostFrames = 0
            self.isRelocking = true
            self.relockWarmup = 0

            let snap = self.mesher.makeSnapshot()
            let fallbackMesh = self.lastMesh
            let fineVoxelMm = self.mesher.voxelSize * 1000.0

            self.meshQueue.async {
                var previewMesh = snap.map {
                    TSDFMesher.extractMesh(from: $0, minWeight: 16, smoothPasses: 1, filterDust: false)
                } ?? MeshData()
                if previewMesh.indices.isEmpty { previewMesh = fallbackMesh }
                let geo = TSDFMesher.makeSceneGeometry(previewMesh, flip: { self.flip($0) }, alpha: 0.88)
                let markerGeo = self.markerCloud(markerWorld.map { self.flip($0) })
                let triCount = previewMesh.indices.count / 3
                DispatchQueue.main.async {
                    guard self.phase == .scanningFine else { return }
                    self.arEye.simdTransform = matrix_identity_float4x4
                    if let geo { self.modelNode.geometry = geo }
                    self.markerNode.geometry = markerGeo
                    self.alert = .waitingRelock
                    self.status = seeded
                        ? String(format: "Lần 2 (%.2f mm): khớp chấm vàng để sửa đè mịn (%d mặt)", fineVoxelMm, triCount)
                        : "Lần 2: đưa máy khớp chấm vàng để bắt lại vị trí"
                }
                self.queue.async {
                    if self.scanGeneration == gen {
                        self.lastMesh = previewMesh
                    }
                    self.isMeshing = false
                }
            }
        }
    }

    func resumeFineScan() {
        guard phase == .finished else { return }
        phase = .scanningFine
        alert = .waitingRelock
        file = nil

        queue.async {
            self.scanGeneration += 1
            let gen = self.scanGeneration
            self.currentPhase = .scanningFine
            self.isMeshing = false
            self.mesher.commitFineLayerForResume()
            let markerWorld = self.markerTracker.worldPositions()
            self.pose = matrix_identity_float4x4
            self.lastQuat = self.currentQuat()
            self.lostFrames = 0
            self.isRelocking = true
            self.relockWarmup = 0

            let existing = self.lastMesh
            let fineVoxelMm = self.mesher.voxelSize * 1000.0
            self.meshQueue.async {
                let geo = TSDFMesher.makeSceneGeometry(existing, flip: { self.flip($0) }, alpha: 0.88)
                let markerGeo = self.markerCloud(markerWorld.map { self.flip($0) })
                let triCount = existing.indices.count / 3
                DispatchQueue.main.async {
                    guard self.phase == .scanningFine, self.scanGeneration == gen else { return }
                    self.arEye.simdTransform = matrix_identity_float4x4
                    if let geo { self.modelNode.geometry = geo }
                    self.markerNode.geometry = markerGeo
                    self.alert = .waitingRelock
                    self.status = String(format: "Bồi mịn (%.2f mm): khớp chấm vàng (%d mặt)", fineVoxelMm, triCount)
                }
            }
        }
    }

    func finishFineScan() {
        guard phase == .scanningFine else { return }
        phase = .finished
        alert = .none
        file = nil

        queue.async {
            self.currentPhase = .finished
            let snap = self.mesher.makeSnapshot()
            let gen = self.scanGeneration
            DispatchQueue.main.async {
                self.liveNode.geometry = nil
                self.markerNode.geometry = nil
                self.alert = .none
                self.status = "Đang ghép & hoàn thiện lưới mịn..."
            }

            self.meshQueue.async {
                var finalMesh = snap.map {
                    TSDFMesher.extractMesh(from: $0, minWeight: 16, smoothPasses: 2, filterDust: true)
                } ?? MeshData()
                if finalMesh.indices.isEmpty, let snap {
                    finalMesh = TSDFMesher.extractMesh(from: snap, minWeight: 10, smoothPasses: 2, filterDust: true)
                }
                var centerScn = SIMD3<Float>()
                if !finalMesh.vertices.isEmpty {
                    var sum = SIMD3<Float>()
                    for v in finalMesh.vertices { sum += self.flip(v) }
                    centerScn = sum / Float(finalMesh.vertices.count)
                }
                let geo = TSDFMesher.makeSceneGeometry(finalMesh, flip: { self.flip($0) }, offset: -centerScn, alpha: 1.0)
                let triCount = finalMesh.indices.count / 3
                let vertCount = finalMesh.vertices.count
                DispatchQueue.main.async {
                    guard self.phase == .finished else { return }
                    if let geo { self.modelNode.geometry = geo }
                    self.markerNode.geometry = nil
                    self.inspectEye.position = SCNVector3(0, 0, 0.35)
                    self.status = triCount > 0 ? "Hoàn tất: \(triCount) mặt (\(vertCount) điểm)" : "Chưa thu được bề mặt"
                }
                self.queue.async {
                    if self.scanGeneration == gen {
                        self.lastMesh = finalMesh
                        if !finalMesh.vertices.isEmpty {
                            self.write(.plyBinary, name: "goc", silent: true)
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
            self.icpCloud = []
            self.icpCloud.reserveCapacity(self.maxICPPoints)
            self.icpKeys = []
            self.icpKeys.reserveCapacity(90000)
            self.icpSum = SIMD3<Float>()
            self.mesher.configureCoarse()
            self.markerTracker.reset()
            self.lastMesh = MeshData()
            self.isMeshing = false
            self.pose = matrix_identity_float4x4
            self.lastQuat = self.currentQuat()
            self.homeFrontCentroid = SIMD3<Float>(0, 0, 0.30)
            self.anchorQuat = nil
            self.lastGoodPose = matrix_identity_float4x4
            self.lastGoodQuat = self.lastQuat
            self.lostFrames = 0
            self.isRelocking = false
            self.relockWarmup = 0
            DispatchQueue.main.async {
                self.liveNode.geometry = nil
                self.modelNode.geometry = nil
                self.markerNode.geometry = nil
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
        if currentPhase == .coarseReady || currentPhase == .finished { return }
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

        let isFine = (currentPhase == .scanningFine)
        let lo: Float = 0.15
        let hiLimitMm: Float = isFine ? min(400, max(200, currentDepthLimit)) : currentDepthLimit
        let hi: Float = hiLimitMm / 1000.0
        let xyMax: Float = isFine ? 0.19 : 0.16

        @inline(__always)
        func depthAt(_ x: Int, _ y: Int) -> Float {
            base.advanced(by: y * row).assumingMemoryBound(to: Float32.self)[x]
        }
        @inline(__always)
        func point(_ x: Int, _ y: Int, _ z: Float) -> SIMD3<Float> {
            SIMD3((Float(x) - cx) * z / fx, (Float(y) - cy) * z / fy, z)
        }

        // Lọc 2 px chuẩn efd34a0: scanSamples theo vùng quét hiện tại, trackSamples giữ bám khi > hi (Lần 2) hoặc khi bắt lại
        var scanSamples: [Sample] = []
        var trackSamples: [Sample] = []
        scanSamples.reserveCapacity(6000)
        trackSamples.reserveCapacity(7500)

        for y in stride(from: 2, to: h - 2, by: 2) {
            for x in stride(from: 2, to: w - 2, by: 2) {
                let z = depthAt(x, y)
                guard z > lo, z <= max(hi, 0.65) else { continue }
                let a = depthAt(x - 2, y), b = depthAt(x + 2, y), c = depthAt(x, y - 2), d = depthAt(x, y + 2)
                guard abs(a - z) < 0.005, abs(b - z) < 0.005, abs(c - z) < 0.005, abs(d - z) < 0.005 else { continue }
                let p = point(x, y, z)
                guard abs(p.x) < 0.22, abs(p.y) < 0.22 else { continue }
                var n = simd_normalize(simd_cross(point(x + 2, y, b) - point(x - 2, y, a),
                                                  point(x, y + 2, d) - point(x, y - 2, c)))
                if simd_dot(n, p) > 0 { n = -n }
                guard -simd_dot(n, simd_normalize(p)) > 0.34 else { continue }
                let smp = Sample(p: p, n: n)
                trackSamples.append(smp)
                if z <= hi && abs(p.x) < xyMax && abs(p.y) < xyMax {
                    scanSamples.append(smp)
                }
            }
        }

        var message = ""
        var frameAlert: ScanAlert = .none

        if currentPhase == .idle {
            message = "Xem trước: \(scanSamples.count) điểm"
        } else if currentPhase == .scanningCoarse || currentPhase == .scanningFine {
            let qNow = currentQuat()
            let isTooFarNow = isFine && (scanSamples.count < 260)
            let liveMarkers = AutoMarkerTracker.extractLiveKeypoints(
                base: base, row: row, w: w, h: h, fx: fx, fy: fy, cx: cx, cy: cy,
                lo: lo, hi: isTooFarNow ? 0.65 : hi, xyMax: isTooFarNow ? 0.22 : xyMax
            )

            if icpCloud.isEmpty {
                if scanSamples.count > 300 {
                    homeFrontCentroid = sampleCentroid(scanSamples)
                    anchorQuat = qNow
                    fuseICP(scanSamples)
                    markerTracker.integrate(live: liveMarkers, pose: pose)
                    mesher.integrate(samples: scanSamples, pose: pose)
                    lastQuat = qNow
                    lastGoodPose = pose
                    lastGoodQuat = qNow
                    lostFrames = 0
                    isRelocking = false
                    message = "Quét thô Lần 1: đang khởi tạo..."
                } else {
                    message = "Đưa vật vào trong \(Int(hiLimitMm)) mm để bắt đầu..."
                }
            } else {
                let alignSamples = isTooFarNow ? trackSamples : scanSamples

                if isRelocking {
                    // Đang ở trạng thái reset về vị trí 0: giữ pose = identity và tự bắt bám ngay bằng marker vàng + 360°
                    pose = matrix_identity_float4x4
                    frameAlert = isFine ? .waitingRelock : .rebalanced

                    if alignSamples.count >= 180,
                       let (matchedPose, _) = tryRelocalize(alignSamples, liveMarkers: liveMarkers, qNow: qNow,
                                                            fx: fx, fy: fy, cx: cx, cy: cy, w: w, h: h) {
                        pose = matchedPose
                        lastGoodPose = matchedPose
                        lastQuat = qNow
                        lastGoodQuat = qNow
                        isRelocking = false
                        lostFrames = 0
                        relockWarmup = 1
                        frameAlert = isTooFarNow ? .tooFar(Int(hiLimitMm)) : .none
                        message = isFine ? "Đã bắt khớp bằng marker Lần 2!" : "Đã tự khớp lại bằng marker!"
                    } else {
                        message = isFine
                            ? "Xoay vùng có chấm vàng vào khung (≤ \(Int(hiLimitMm)) mm)"
                            : "Đã reset về 0 — xoay vùng có chấm vàng vào khung"
                    }
                } else if alignSamples.count > 250 {
                    let pred = predictedPoseFrom(basePose: pose, baseQuat: lastQuat, qNow: qNow)
                    let rotDiff = simd_length(SIMD3(
                        pred.columns.0.x - pose.columns.0.x,
                        pred.columns.0.y - pose.columns.0.y,
                        pred.columns.0.z - pose.columns.0.z
                    ))
                    var rms = align(alignSamples, initPose: pred, prevPose: pose, checkMotionGate: true,
                                    fx: fx, fy: fy, cx: cx, cy: cy, w: w, h: h)
                        ?? (rotDiff > 0.02 ? align(alignSamples, initPose: pose, prevPose: pose, checkMotionGate: true,
                                                    fx: fx, fy: fy, cx: cx, cy: cy, w: w, h: h) : nil)

                    // Cứu bám tức thì ngay trong frame bằng marker vàng khi người dùng xoay vật ngẫu nhiên
                    if rms == nil && markerTracker.lockedCount >= 4 && liveMarkers.count >= 4 {
                        let markerPoses = markerTracker.estimatePoses(from: liveMarkers)
                        if !markerPoses.isEmpty {
                            let savedPose = pose
                            var bestRescued: (simd_float4x4, Float)?
                            for mp in markerPoses.prefix(2) {
                                if let r = align(alignSamples, initPose: mp, prevPose: mp, checkMotionGate: false,
                                                 fx: fx, fy: fy, cx: cx, cy: cy, w: w, h: h), r < 0.0026 {
                                    if bestRescued == nil || r < bestRescued!.1 {
                                        bestRescued = (pose, r)
                                    }
                                }
                            }
                            if let (rp, rr) = bestRescued {
                                pose = rp
                                rms = rr
                            } else {
                                pose = savedPose
                            }
                        }
                    }

                    if let rms {
                        lastQuat = qNow
                        lastGoodPose = pose
                        lastGoodQuat = qNow
                        lostFrames = 0
                        if relockWarmup > 0 {
                            relockWarmup -= 1
                            frameAlert = isTooFarNow ? .tooFar(Int(hiLimitMm)) : .none
                            message = isFine ? "Đã khớp Lần 2..." : "Đã bám lại..."
                        } else if isTooFarNow {
                            frameAlert = .tooFar(Int(hiLimitMm))
                            message = "Quá xa (> \(Int(hiLimitMm)) mm) · \(lastMesh.indices.count / 3) mặt · \(markerTracker.markers.count) marker vàng"
                        } else {
                            if isFine {
                                if rms < 0.0018 { fuseICP(scanSamples) }
                                if rms < 0.0019 { markerTracker.integrate(live: liveMarkers, pose: pose) }
                                if rms < 0.0020 { mesher.integrate(samples: scanSamples, pose: pose) }
                                message = "Quét mịn Lần 2: \(lastMesh.indices.count / 3) mặt · \(markerTracker.markers.count) marker vàng"
                            } else {
                                if rms < 0.0025 { fuseICP(scanSamples) }
                                if rms < 0.0022 {
                                    markerTracker.integrate(live: liveMarkers, pose: pose)
                                    mesher.integrate(samples: scanSamples, pose: pose)
                                }
                                message = "Quét thô Lần 1: \(lastMesh.indices.count / 3) mặt · \(markerTracker.markers.count) marker vàng"
                            }
                        }
                    } else {
                        lostFrames += 1
                        if lostFrames >= 3 {
                            isRelocking = true
                            pose = matrix_identity_float4x4
                            frameAlert = .rebalanced
                            message = "Mất bám — xoay vùng có chấm vàng vào khung"
                        } else {
                            frameAlert = isTooFarNow ? .tooFar(Int(hiLimitMm)) : .none
                            message = isFine
                                ? "Quét mịn Lần 2: \(lastMesh.indices.count / 3) mặt"
                                : "Quét thô Lần 1: \(lastMesh.indices.count / 3) mặt"
                        }
                    }
                } else {
                    lostFrames += 1
                    if lostFrames >= 3 {
                        isRelocking = true
                        pose = matrix_identity_float4x4
                        frameAlert = .rebalanced
                        message = "Đã reset về 0 — xoay vùng có chấm vàng vào khung"
                    } else {
                        frameAlert = isTooFarNow ? .tooFar(Int(hiLimitMm)) : .none
                        message = isTooFarNow
                            ? "Quá xa (> \(Int(hiLimitMm)) mm) — đưa máy lại gần"
                            : "Đưa vật vào gần khung hình"
                    }
                }
            }
        }

        let currentEye = flipMat * pose * flipMat

        let showLivePoints = (frame % 3 == 0) &&
            (currentPhase == .idle || (currentPhase == .scanningCoarse && lastMesh.indices.isEmpty && !isRelocking))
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

        let isActiveScan = (currentPhase == .scanningCoarse || currentPhase == .scanningFine)
        if isActiveScan && !isMeshing && frame % 6 == 0, let snap = mesher.makeSnapshot() {
            isMeshing = true
            let gen = scanGeneration
            let liveMinW: UInt8 = isFine ? 16 : 12
            let targetPhase = currentPhase
            let markerPts = self.markerTracker.worldPositions().map { self.flip($0) }
            meshQueue.async {
                let mesh = TSDFMesher.extractMesh(from: snap, minWeight: liveMinW, smoothPasses: 1, filterDust: false)
                let geo = TSDFMesher.makeSceneGeometry(mesh, flip: { self.flip($0) }, alpha: 0.90)
                let markerGeo = self.markerCloud(markerPts)
                DispatchQueue.main.async {
                    guard self.phase == targetPhase else { return }
                    if let geo {
                        self.liveNode.geometry = nil
                        self.modelNode.geometry = geo
                    }
                    self.markerNode.geometry = markerGeo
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
        let clearLiveNow = isActiveScan && !showLivePoints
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

    private func sampleCentroid(_ samples: [Sample]) -> SIMD3<Float> {
        guard !samples.isEmpty else { return SIMD3(0, 0, 0.30) }
        var sum = SIMD3<Float>()
        for s in samples { sum += s.p }
        return sum / Float(samples.count)
    }

    private func predictedPoseFrom(basePose: simd_float4x4, baseQuat: simd_quatf?, qNow: simd_quatf?) -> simd_float4x4 {
        guard let q0 = baseQuat, let q1 = qNow, !icpCloud.isEmpty else { return basePose }
        let rDevDelta = simd_float3x3(q0.inverse * q1)
        let rCamDelta = camFromDev * rDevDelta * camFromDev
        let rOld = simd_float3x3(
            SIMD3(basePose.columns.0.x, basePose.columns.0.y, basePose.columns.0.z),
            SIMD3(basePose.columns.1.x, basePose.columns.1.y, basePose.columns.1.z),
            SIMD3(basePose.columns.2.x, basePose.columns.2.y, basePose.columns.2.z)
        )
        let rNew = rOld * rCamDelta
        let cWorld = icpSum / Float(icpCloud.count)
        let cCam4 = basePose.inverse * SIMD4(cWorld, 1)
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

    private func makePose(rot: simd_float3x3, targetWorld: SIMD3<Float>, cCam: SIMD3<Float>) -> simd_float4x4 {
        let t = targetWorld - rot * cCam
        return simd_float4x4(
            SIMD4(rot.columns.0, 0),
            SIMD4(rot.columns.1, 0),
            SIMD4(rot.columns.2, 0),
            SIMD4(t, 1)
        )
    }

    private func projectICP(using camPose: simd_float4x4, ref: inout [Sample?], zbuf: inout [Float],
                            fx: Float, fy: Float, cx: Float, cy: Float, w: Int, h: Int) {
        let gw = w / 4, gh = h / 4
        for i in 0..<ref.count { ref[i] = nil; zbuf[i] = .greatestFiniteMagnitude }
        let toCam = camPose.inverse
        for m in icpCloud {
            let q = toCam * SIMD4(m.p, 1)
            guard q.z > 0.05 else { continue }
            let u = Int((q.x * fx / q.z + cx) / 4), v = Int((q.y * fy / q.z + cy) / 4)
            guard u >= 0 && v >= 0 && u < gw && v < gh else { continue }
            let i = v * gw + u
            if q.z < zbuf[i] { zbuf[i] = q.z; ref[i] = m }
        }
    }

    // Tự bắt lại tức thì bằng Marker 3D PPF (mọi góc xoay ngẫu nhiên) trước rồi mới fallback về vị trí 0 / con quay 360°
    private func tryRelocalize(_ samples: [Sample], liveMarkers: [VirtualMarker], qNow: simd_quatf?,
                               fx: Float, fy: Float, cx: Float, cy: Float, w: Int, h: Int) -> (simd_float4x4, Float)? {
        guard !icpCloud.isEmpty else { return nil }
        let cWorld = icpSum / Float(icpCloud.count)
        let cCam = sampleCentroid(samples)

        var shortlist: [simd_float4x4] = []
        shortlist.reserveCapacity(9)

        // Ưu tiên #1: Ứng viên từ Marker vàng tự tạo (bắt lại chính xác ngay cả khi xoay vật bằng tay trước camera cố định)
        let markerPoses = markerTracker.estimatePoses(from: liveMarkers)
        shortlist.append(contentsOf: markerPoses)

        var candidates: [simd_float4x4] = []
        candidates.reserveCapacity(11)

        // 0: Khớp mặt trước trực diện tại vị trí 0
        let idRot = simd_float3x3(diagonal: SIMD3<Float>(repeating: 1))
        candidates.append(makePose(rot: idRot, targetWorld: homeFrontCentroid, cCam: cCam))

        // 1: Dự đoán con quay CoreMotion từ vị trí bám tốt gần nhất
        candidates.append(predictedPoseFrom(basePose: lastGoodPose, baseQuat: lastGoodQuat, qNow: qNow))

        // 2: Chính vị trí bám tốt gần nhất
        candidates.append(lastGoodPose)

        // 3..10: Xoay 360° quanh tâm vật có bù độ dày từ tâm -> mặt trước
        let thickness = max(0.02, min(0.12, simd_length(cWorld - homeFrontCentroid)))
        let baseRot: simd_float3x3
        if let q0 = anchorQuat, let q1 = qNow {
            baseRot = camFromDev * simd_float3x3(q0.inverse * q1) * camFromDev
        } else {
            baseRot = idRot
        }
        let yawAngles: [Float] = [0, 0.785, -0.785, 1.571, -1.571, 2.356, -2.356, 3.1416]
        for ang in yawAngles {
            let rYaw = simd_float3x3(simd_quatf(angle: ang, axis: SIMD3(0, 1, 0))) * baseRot
            let frontTarget = cWorld - rYaw.columns.2 * thickness
            candidates.append(makePose(rot: rYaw, targetWorld: frontTarget, cCam: cCam))
        }

        let gw = w / 4, gh = h / 4
        var ref = [Sample?](repeating: nil, count: gw * gh)
        var zbuf = [Float](repeating: .greatestFiniteMagnitude, count: gw * gh)

        var orbitRanked: [(idx: Int, score: Float)] = []
        orbitRanked.reserveCapacity(8)
        for ci in 3..<candidates.count {
            let cand = candidates[ci]
            projectICP(using: cand, ref: &ref, zbuf: &zbuf, fx: fx, fy: fy, cx: cx, cy: cy, w: w, h: h)
            let toCam = cand.inverse
            var hits = 0
            var absSum: Float = 0
            for j in stride(from: 0, to: samples.count, by: 8) {
                let q4 = cand * SIMD4(samples[j].p, 1), n4 = cand * SIMD4(samples[j].n, 0)
                let q = SIMD3(q4.x, q4.y, q4.z)
                let qc = toCam * SIMD4(q, 1)
                guard qc.z > 0.05 else { continue }
                let u = Int((qc.x * fx / qc.z + cx) / 4), v = Int((qc.y * fy / qc.z + cy) / 4)
                guard u >= 0 && v >= 0 && u < gw && v < gh else { continue }
                guard let m = ref[v * gw + u],
                      simd_distance(q, m.p) < 0.08,
                      simd_dot(SIMD3(n4.x, n4.y, n4.z), m.n) > 0.50 else { continue }
                hits += 1
                absSum += abs(simd_dot(q - m.p, m.n))
            }
            if hits >= 30 {
                let meanErr = absSum / Float(hits)
                orbitRanked.append((ci, Float(hits) / max(0.003, meanErr)))
            }
        }
        orbitRanked.sort { $0.score > $1.score }

        shortlist.append(contentsOf: [candidates[0], candidates[1], candidates[2]])
        for item in orbitRanked.prefix(2) {
            shortlist.append(candidates[item.idx])
        }

        let savedPose = pose
        var bestMatch: (simd_float4x4, Float)?
        for cand in shortlist {
            if let rms = align(samples, initPose: cand, prevPose: cand, checkMotionGate: false,
                               fx: fx, fy: fy, cx: cx, cy: cy, w: w, h: h) {
                if bestMatch == nil || rms < bestMatch!.1 {
                    bestMatch = (pose, rms)
                }
            }
        }
        pose = savedPose
        return bestMatch
    }

    // ICP point-to-plane chiếu lại 4 bước (0,2,4,6) với tra lân cận ở vòng thô để bám bền khi xoay góc nhanh
    private func align(_ samples: [Sample], initPose: simd_float4x4, prevPose: simd_float4x4, checkMotionGate: Bool,
                       fx: Float, fy: Float, cx: Float, cy: Float, w: Int, h: Int) -> Float? {
        let gw = w / 4, gh = h / 4
        var ref = [Sample?](repeating: nil, count: gw * gh)
        var zbuf = [Float](repeating: .greatestFiniteMagnitude, count: gw * gh)

        var t = initPose
        var rms: Float = 1
        var count = 0

        for iter in 0..<8 {
            if iter == 0 || iter == 2 || iter == 4 || iter == 6 {
                projectICP(using: t, ref: &ref, zbuf: &zbuf, fx: fx, fy: fy, cx: cx, cy: cy, w: w, h: h)
            }
            let toCam = t.inverse
            let isCoarseIter = (iter < 2)
            let minNormalDot: Float = isCoarseIter ? 0.50 : 0.65
            let maxDist: Float
            if checkMotionGate {
                maxDist = iter < 3 ? 0.035 : 0.012
            } else {
                maxDist = iter < 3 ? 0.075 : (iter < 5 ? 0.035 : 0.014)
            }

            var center = SIMD3<Float>()
            var pairs: [(SIMD3<Float>, Sample)] = []
            pairs.reserveCapacity(samples.count / 4 + 1)

            for j in stride(from: 0, to: samples.count, by: 4) {
                let q4 = t * SIMD4(samples[j].p, 1), n4 = t * SIMD4(samples[j].n, 0)
                let q = SIMD3(q4.x, q4.y, q4.z)
                let qc = toCam * SIMD4(q, 1)
                guard qc.z > 0.05 else { continue }
                let u = Int((qc.x * fx / qc.z + cx) / 4), v = Int((qc.y * fy / qc.z + cy) / 4)
                guard u >= 0 && v >= 0 && u < gw && v < gh else { continue }
                let idx = v * gw + u
                let cand: Sample?
                if isCoarseIter && u >= 1 && v >= 1 && u < gw - 1 && v < gh - 1 {
                    cand = ref[idx] ?? ref[idx - 1] ?? ref[idx + 1] ?? ref[idx - gw] ?? ref[idx + gw]
                } else {
                    cand = ref[idx]
                }
                guard let m = cand,
                      simd_distance(q, m.p) < maxDist,
                      simd_dot(SIMD3(n4.x, n4.y, n4.z), m.n) > minNormalDot else { continue }
                pairs.append((q, m))
                center += q
            }

            count = pairs.count
            guard count >= (checkMotionGate ? 101 : 90) else { return nil }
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

        guard rms < 0.003 else { return nil }
        guard t.columns.0.x.isFinite && t.columns.1.y.isFinite && t.columns.2.z.isFinite &&
              t.columns.3.x.isFinite && t.columns.3.y.isFinite && t.columns.3.z.isFinite else { return nil }

        if checkMotionGate {
            let dAngle = rotationAngle(prevPose, t)
            let dTrans = simd_distance(
                SIMD3(prevPose.columns.3.x, prevPose.columns.3.y, prevPose.columns.3.z),
                SIMD3(t.columns.3.x, t.columns.3.y, t.columns.3.z)
            )
            guard dAngle <= 0.35 && dTrans <= 0.06 else { return nil }
        }

        pose = t
        return rms
    }

    private func fuseICP(_ samples: [Sample]) {
        guard icpCloud.count < maxICPPoints else { return }
        for s in samples {
            if icpCloud.count >= maxICPPoints { break }
            let p4 = pose * SIMD4(s.p, 1), n4 = pose * SIMD4(s.n, 0)
            let p = SIMD3(p4.x, p4.y, p4.z)
            let n = SIMD3(n4.x, n4.y, n4.z)
            let ik = SIMD3<Int32>(Int32(floor(p.x * 333)), Int32(floor(p.y * 333)), Int32(floor(p.z * 333)))
            if icpKeys.insert(ik).inserted {
                icpCloud.append(Sample(p: p, n: n))
                icpSum += p
            }
        }
    }

    private func flip(_ p: SIMD3<Float>) -> SIMD3<Float> { SIMD3(p.x, -p.y, -p.z) }

    private func cloud(_ pts: [SIMD3<Float>], _ color: UIColor,
                       pointSize: CGFloat = 0.001, minRadius: CGFloat = 1, maxRadius: CGFloat = 4) -> SCNGeometry? {
        if pts.isEmpty { return nil }
        let src = SCNGeometrySource(vertices: pts.map { SCNVector3($0.x, $0.y, $0.z) })
        let el = SCNGeometryElement(indices: (0..<Int32(pts.count)).map { $0 }, primitiveType: .point)
        el.pointSize = pointSize
        el.minimumPointScreenSpaceRadius = minRadius
        el.maximumPointScreenSpaceRadius = maxRadius
        let g = SCNGeometry(sources: [src], elements: [el])
        g.firstMaterial?.lightingModel = .constant
        g.firstMaterial?.diffuse.contents = color
        return g
    }

    private func markerCloud(_ pts: [SIMD3<Float>]) -> SCNGeometry? {
        cloud(pts, UIColor(red: 1.0, green: 0.88, blue: 0.12, alpha: 0.96),
              pointSize: 0.004, minRadius: 3.5, maxRadius: 6.0)
    }

    private func write(_ f: Format, name: String, silent: Bool = false) {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

        if lastMesh.indices.isEmpty {
            let mw: UInt8 = (currentPhase == .scanningCoarse || currentPhase == .coarseReady) ? 12 : 16
            lastMesh = mesher.extractMesh(minWeight: mw, smoothPasses: 2, filterDust: true)
        }
        guard !lastMesh.vertices.isEmpty else {
            if !silent {
                DispatchQueue.main.async { self.status = "Chưa có dữ liệu để xuất" }
            }
            return
        }

        if f == .stl || f == .obj {
            let ext = (f == .stl) ? "stl" : "obj"
            let data = (f == .stl) ? TSDFMesher.encodeSTL(lastMesh) : TSDFMesher.encodeOBJ(lastMesh)
            let url = dir.appendingPathComponent("\(name)_\(Int(Date().timeIntervalSince1970)).\(ext)")
            do {
                try data.write(to: url)
                let triCount = lastMesh.indices.count / 3
                let vCount = lastMesh.vertices.count
                if !silent {
                    DispatchQueue.main.async { self.file = url; self.status = "Đã xuất \(triCount) mặt (\(vCount) điểm)" }
                }
            } catch {
                if !silent {
                    DispatchQueue.main.async { self.status = "Lỗi lưu file" }
                }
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
        let triCount = lastMesh.indices.count / 3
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
            if !silent {
                DispatchQueue.main.async { self.file = url; self.status = "Đã xuất \(vCount) điểm (\(triCount) mặt)" }
            }
        } catch {
            if !silent {
                DispatchQueue.main.async { self.status = "Lỗi lưu file" }
            }
        }
    }
}
