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

enum ScanObjectMode: String, CaseIterable {
    case staticModel = "Model tĩnh"
    case turntable = "Bàn xoay"
}

enum ScanMarkerMode: String, CaseIterable {
    case noMarker = "No-Marker"
    case marker = "Marker"
}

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
                VStack(spacing: 6) {
                    Picker("Chế độ vật", selection: $s.objectMode) {
                        ForEach(ScanObjectMode.allCases, id: \.self) { m in Text(m.rawValue).tag(m) }
                    }
                    .pickerStyle(.segmented)

                    Picker("Chế độ bám", selection: $s.markerMode) {
                        ForEach(ScanMarkerMode.allCases, id: \.self) { m in Text(m.rawValue).tag(m) }
                    }
                    .pickerStyle(.segmented)
                }
                .padding(.horizontal)

                if !s.isCurrentModeReady {
                    Text("Chế độ này sẽ hỗ trợ ở bản tiếp theo")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                HStack {
                    Text("Độ sâu \(Int(s.depth)) mm")
                        .font(.caption)
                        .frame(width: 110, alignment: .leading)
                    Slider(value: $s.depth, in: 120...800)
                }
                .padding(.horizontal)

                Button("Quét") { s.startScan() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(!s.isCurrentModeReady)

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
        v.antialiasingMode = .none
        v.contentScaleFactor = min(UIScreen.main.scale, 2.0)
        v.preferredFramesPerSecond = 30
        return v
    }

    func updateUIView(_ v: SCNView, context: Context) {
        if v.pointOfView !== pointOfView { v.pointOfView = pointOfView }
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

struct Voxel { var p = SIMD3<Float>(), n = SIMD3<Float>(); var c: Float = 0 }
struct Sample {
    var p: SIMD3<Float>
    var n: SIMD3<Float>
    var gray: Float = 0
    var gx: Float = 0
    var gy: Float = 0
}
struct ICPPoint {
    var p: SIMD3<Float>
    var n: SIMD3<Float>
    var gray: Float
}

final class Scanner: NSObject, ObservableObject, AVCaptureDataOutputSynchronizerDelegate {
    @Published var depth: Float = 450
    @Published var phase: ScanPhase = .idle
    @Published var objectMode: ScanObjectMode = .staticModel
    @Published var markerMode: ScanMarkerMode = .noMarker
    @Published var status = "Đang mở camera..."
    @Published var file: URL?

    var isCurrentModeReady: Bool { objectMode == .staticModel && markerMode == .noMarker }

    let scene = SCNScene()
    let arEye = SCNNode()
    let inspectEye = SCNNode()
    let session = AVCaptureSession()

    private let liveNode = SCNNode()
    private let chunkContainer = SCNNode()
    private let modelNode = SCNNode()
    private let markerNode = SCNNode()
    private let depthOutput = AVCaptureDepthDataOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private var outputSynchronizer: AVCaptureDataOutputSynchronizer?
    private let queue = DispatchQueue(label: "scan", qos: .userInteractive)
    private let meshQueue = DispatchQueue(label: "mesh", qos: .userInitiated)
    private let relocQueue = DispatchQueue(label: "reloc", qos: .utility)
    private let motion = CMMotionManager()

    private let mesher = TSDFMesher()
    private let relocalizer = MarkerRelocalizer()
    private var lastMesh = MeshData()
    private var meshCellMap: [Int32] = []
    private var chunkNodes: [Int: SCNNode] = [:]
    private var chunkTriCounts = [Int](repeating: 0, count: TSDFMesher.totalChunks)
    private var liveTriCount = 0
    private var isMeshing = false
    private var lastMeshFinishTime: CFTimeInterval = 0
    private var goodFrameCount = 0
    private var scanGeneration = 0

    private var model: [SIMD3<Int32>: Voxel] = [:]
    private let maxModelPoints = 220000
    private let maxICPPoints = 40000
    private var icpBuckets = [[ICPPoint]](repeating: [], count: TSDFMesher.totalChunks + 1)
    private var icpCount = 0
    private var icpSum = SIMD3<Float>()
    private var icpOrigin = SIMD3<Float>()
    private var icpOriginReady = false
    private var icpKeys = Set<SIMD3<Int32>>()
    private var pose = matrix_identity_float4x4
    private var lastQuat: simd_quatf?
    private var isRelocBusy = false
    private var lockedMarkerCount = 0
    private var lostFrames = 0
    private var pendingRelocCandidates: [simd_float4x4] = []
    private var currentDepthLimit: Float = 450
    private var currentPhase: ScanPhase = .idle
    private var frame = 0

    // Chuyển đổi giữa hệ tọa độ camera (+X phải, +Y xuống, +Z tới) và SceneKit (+X phải, +Y lên, -Z tới)
    private let flipMat = simd_float4x4(diagonal: SIMD4<Float>(1, -1, -1, 1))
    // Chuyển đổi giữa hệ tọa độ thiết bị CoreMotion (+X phải, +Y lên, +Z ra màn hình) và camera chân dung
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
        scene.rootNode.addChildNode(chunkContainer)
        scene.rootNode.addChildNode(modelNode)
        scene.rootNode.addChildNode(markerNode)
    }

    private func clearLiveChunks() {
        for node in chunkNodes.values {
            node.removeFromParentNode()
        }
        chunkNodes.removeAll(keepingCapacity: true)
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
        if session.canAddOutput(depthOutput) { session.addOutput(depthOutput) }

        if let dc = depthOutput.connection(with: .depthData) ?? depthOutput.connections.first {
            if dc.isVideoOrientationSupported { dc.videoOrientation = .portrait }
            if dc.isVideoMirroringSupported { dc.isVideoMirrored = false }
        }

        videoOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        ]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }

        if let vc = videoOutput.connection(with: .video) ?? videoOutput.connections.first {
            if vc.isVideoOrientationSupported { vc.videoOrientation = .portrait }
            if vc.isVideoMirroringSupported { vc.isVideoMirrored = false }
        }

        let best = dev.activeFormat.supportedDepthDataFormats
            .filter { CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_DepthFloat32 }
            .max { CMVideoFormatDescriptionGetDimensions($0.formatDescription).width
                 < CMVideoFormatDescriptionGetDimensions($1.formatDescription).width }
        if let best = best, (try? dev.lockForConfiguration()) != nil {
            dev.activeDepthDataFormat = best
            dev.unlockForConfiguration()
        }

        let sync = AVCaptureDataOutputSynchronizer(dataOutputs: [depthOutput, videoOutput])
        sync.setDelegate(self, queue: queue)
        outputSynchronizer = sync

        session.commitConfiguration()
        session.startRunning()
    }

    private func resetTrackingBuffers() {
        model = [:]
        model.reserveCapacity(262144)
        for i in 0..<icpBuckets.count { icpBuckets[i].removeAll(keepingCapacity: true) }
        icpCount = 0
        icpSum = SIMD3<Float>()
        icpOrigin = SIMD3<Float>()
        icpOriginReady = false
        icpKeys = []
        icpKeys.reserveCapacity(65536)
    }

    func volumePressed() {
        switch phase {
        case .idle:
            if isCurrentModeReady { startScan() }
        case .scanning: stopScan()
        case .finished: break
        }
    }

    func startScan() {
        guard phase == .idle, isCurrentModeReady else { return }
        let chosenDepth = depth
        phase = .scanning
        file = nil

        queue.async {
            self.scanGeneration += 1
            self.currentDepthLimit = chosenDepth
            self.currentPhase = .scanning
            self.resetTrackingBuffers()
            self.mesher.reset()
            self.relocQueue.async { self.relocalizer.reset() }
            self.lastMesh = MeshData()
            self.isMeshing = false
            self.lastMeshFinishTime = 0
            for i in 0..<self.chunkTriCounts.count { self.chunkTriCounts[i] = 0 }
            self.liveTriCount = 0
            self.goodFrameCount = 0
            self.isRelocBusy = false
            self.lockedMarkerCount = 0
            self.lostFrames = 0
            self.pendingRelocCandidates.removeAll(keepingCapacity: true)
            self.pose = matrix_identity_float4x4
            self.lastQuat = self.currentQuat()

            DispatchQueue.main.async {
                self.liveNode.geometry = nil
                self.clearLiveChunks()
                self.modelNode.geometry = nil
                self.markerNode.geometry = nil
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
            let snap = self.mesher.makeSnapshot()
            let gen = self.scanGeneration
            DispatchQueue.main.async {
                self.liveNode.geometry = nil
                self.markerNode.geometry = nil
                self.status = "Đang hoàn thiện mesh..."
            }

            self.meshQueue.async {
                var finalCellMap: [Int32] = []
                let rawMesh = snap.map {
                    TSDFMesher.extractMesh(from: $0, minWeight: 12, smoothPasses: 2, cellMap: &finalCellMap)
                } ?? MeshData()
                let finalMesh = TSDFMesher.removeSmallIslands(rawMesh)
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
                    SCNTransaction.begin()
                    SCNTransaction.animationDuration = 0
                    self.clearLiveChunks()
                    if let geo { self.modelNode.geometry = geo }
                    SCNTransaction.commit()
                    self.inspectEye.position = SCNVector3(0, 0, 0.35)
                    self.status = triCount > 0 ? "Hoàn tất: \(triCount) mặt" : "Chưa thu được bề mặt"
                }
                self.queue.async {
                    if self.scanGeneration == gen {
                        self.lastMesh = finalMesh
                        self.write(.plyBinary, name: "goc", silent: true)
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
            self.mesher.reset()
            self.relocQueue.async { self.relocalizer.reset() }
            self.lastMesh = MeshData()
            self.isMeshing = false
            self.lastMeshFinishTime = 0
            for i in 0..<self.chunkTriCounts.count { self.chunkTriCounts[i] = 0 }
            self.liveTriCount = 0
            self.goodFrameCount = 0
            self.isRelocBusy = false
            self.lockedMarkerCount = 0
            self.lostFrames = 0
            self.pendingRelocCandidates.removeAll(keepingCapacity: true)
            self.pose = matrix_identity_float4x4
            self.lastQuat = self.currentQuat()
            DispatchQueue.main.async {
                self.liveNode.geometry = nil
                self.clearLiveChunks()
                self.modelNode.geometry = nil
                self.markerNode.geometry = nil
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
        guard let syncedDepth = synchronizedDataCollection.synchronizedData(for: depthOutput) as? AVCaptureSynchronizedDepthData,
              !syncedDepth.depthDataWasDropped else { return }

        var videoBuffer: CVPixelBuffer? = nil
        if let syncedVideo = synchronizedDataCollection.synchronizedData(for: videoOutput) as? AVCaptureSynchronizedSampleBufferData,
           !syncedVideo.sampleBufferWasDropped {
            videoBuffer = CMSampleBufferGetImageBuffer(syncedVideo.sampleBuffer)
        }

        processFrame(depthData: syncedDepth.depthData, videoBuffer: videoBuffer)
    }

    private func processFrame(depthData: AVDepthData, videoBuffer: CVPixelBuffer?) {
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

        var lockedVideo: CVPixelBuffer? = nil
        var yBase: UnsafePointer<UInt8>? = nil
        var vw = 0, vh = 0, yRow = 0
        if let vb = videoBuffer, CVPixelBufferGetPlaneCount(vb) > 0 {
            CVPixelBufferLockBaseAddress(vb, .readOnly)
            if let rawY = CVPixelBufferGetBaseAddressOfPlane(vb, 0) {
                lockedVideo = vb
                yBase = UnsafePointer(rawY.assumingMemoryBound(to: UInt8.self))
                vw = CVPixelBufferGetWidthOfPlane(vb, 0)
                vh = CVPixelBufferGetHeightOfPlane(vb, 0)
                yRow = CVPixelBufferGetBytesPerRowOfPlane(vb, 0)
            } else {
                CVPixelBufferUnlockBaseAddress(vb, .readOnly)
            }
        }
        defer {
            if let vb = lockedVideo {
                CVPixelBufferUnlockBaseAddress(vb, .readOnly)
            }
        }
        let hasGray = (yBase != nil && vw > 4 && vh > 4)
        let sxStep = hasGray ? max(1, vw / w) : 1
        let syStep = hasGray ? max(1, vh / h) : 1

        let k = cal.intrinsicMatrix
        let s = Float(w) / Float(cal.intrinsicMatrixReferenceDimensions.width)
        let fx = k[0][0] * s, fy = k[1][1] * s, cx = k[2][0] * s, cy = k[2][1] * s
        let yfov = 2.0 * atan(Double(h) / (2.0 * Double(fy))) * 180.0 / .pi
        let lo: Float = 0.12
        let hi = currentDepthLimit / 1000

        func depthAt(_ x: Int, _ y: Int) -> Float {
            base.advanced(by: y * row).assumingMemoryBound(to: Float32.self)[x]
        }
        func point(_ x: Int, _ y: Int, _ z: Float) -> SIMD3<Float> {
            SIMD3((Float(x) - cx) * z / fx, (Float(y) - cy) * z / fy, z)
        }

        var samples: [Sample] = []
        samples.reserveCapacity(20000)
        for y in stride(from: 2, to: h - 2, by: 2) {
            for x in stride(from: 2, to: w - 2, by: 2) {
                let z = depthAt(x, y)
                guard z > lo, z < hi else { continue }
                let p = point(x, y, z)
                guard abs(p.x) < 0.145, abs(p.y) < 0.145 else { continue }
                let a = depthAt(x - 2, y), b = depthAt(x + 2, y), c = depthAt(x, y - 2), d = depthAt(x, y + 2)
                guard abs(a - z) < 0.005, abs(b - z) < 0.005, abs(c - z) < 0.005, abs(d - z) < 0.005 else { continue }
                var n = simd_normalize(simd_cross(point(x + 2, y, b) - point(x - 2, y, a),
                                                  point(x, y + 2, d) - point(x, y - 2, c)))
                if simd_dot(n, p) > 0 { n = -n }
                if -simd_dot(n, simd_normalize(p)) > 0.34 {
                    if let yb = yBase, hasGray {
                        let vx = min(vw - 1 - sxStep, max(sxStep, x * vw / w))
                        let vy = min(vh - 1 - syStep, max(syStep, y * vh / h))
                        let rOff = vy * yRow
                        let gray = Float(yb[rOff + vx]) / 255.0
                        let gx = (Float(yb[rOff + vx + sxStep]) - Float(yb[rOff + vx - sxStep])) * (0.5 / 255.0)
                        let gy = (Float(yb[(vy + syStep) * yRow + vx]) - Float(yb[(vy - syStep) * yRow + vx])) * (0.5 / 255.0)
                        samples.append(Sample(p: p, n: n, gray: gray, gx: gx, gy: gy))
                    } else {
                        samples.append(Sample(p: p, n: n))
                    }
                }
            }
        }

        let thermal = ProcessInfo.processInfo.thermalState
        let liveInterval: CFTimeInterval = (thermal == .critical) ? 0.50 : ((thermal == .serious) ? 0.28 : 0.14)
        let thermalNote = (thermal == .serious || thermal == .critical) ? " • Máy nóng" : ""

        var message = currentPhase == .scanning
            ? "Đưa vật vào khung (12–\(Int(currentDepthLimit / 10)) cm)" + thermalNote
            : (icpCount == 0 ? "Xem trước: \(samples.count) điểm" : "Đã dừng: \(lastMesh.indices.count / 3) mặt")

        if currentPhase == .scanning && samples.count > 200 {
            let qNow = currentQuat()
            if icpCount == 0 {
                goodFrameCount = 1
                fuse(samples, updateModel: true)
                mesher.integrate(samples: samples, pose: pose)
                lastQuat = qNow
                if !isRelocBusy {
                    scheduleRelocUpdate(samples: samples, pose: pose, gen: scanGeneration)
                }
                message = "Đang quét: \(model.count) điểm" + thermalNote
            } else {
                let pred = predictedPose(qNow: qNow)
                let rotDiff = simd_length(SIMD3(
                    pred.columns.0.x - pose.columns.0.x,
                    pred.columns.0.y - pose.columns.0.y,
                    pred.columns.0.z - pose.columns.0.z
                ))
                let res = align(samples, initPose: pred, fx: fx, fy: fy, cx: cx, cy: cy, w: w, h: h, hasGray: hasGray)
                    ?? (rotDiff > 0.02 ? align(samples, initPose: pose, fx: fx, fy: fy, cx: cx, cy: cy, w: w, h: h, hasGray: hasGray) : nil)
                if let res {
                    pose = res.pose
                    lastQuat = qNow
                    lostFrames = 0
                    pendingRelocCandidates.removeAll(keepingCapacity: true)
                    if res.rms < 0.0025 { fuse(samples, updateModel: frame % 3 == 0) }
                    if res.rms < 0.0022 {
                        goodFrameCount += 1
                        mesher.integrate(samples: samples, pose: pose)
                        if goodFrameCount % 10 == 1 && !isRelocBusy {
                            scheduleRelocUpdate(samples: samples, pose: pose, gen: scanGeneration)
                        }
                    }
                    message = "Đang quét: \(liveTriCount) mặt • \(lockedMarkerCount) mốc" + thermalNote
                } else {
                    lostFrames += 1
                    var relocalized = false
                    if !pendingRelocCandidates.isEmpty {
                        let cands = pendingRelocCandidates
                        pendingRelocCandidates.removeAll(keepingCapacity: true)
                        for cand in cands {
                            if let fit = align(samples, initPose: cand, fx: fx, fy: fy, cx: cx, cy: cy, w: w, h: h, hasGray: hasGray, wideCapture: true),
                               fit.rms < 0.0020, fit.inlierRatio >= 0.45 {
                                pose = fit.pose
                                lastQuat = qNow
                                lostFrames = 0
                                relocalized = true
                                message = "Đã tự bám lại! \(liveTriCount) mặt • \(lockedMarkerCount) mốc" + thermalNote
                                break
                            }
                        }
                    }
                    if !relocalized {
                        if !isRelocBusy && lockedMarkerCount >= 6 {
                            scheduleRelocSearch(samples: samples, gen: scanGeneration)
                        }
                        message = (lockedMarkerCount >= 6
                            ? "Đang tìm lại góc... (\(lockedMarkerCount) mốc)"
                            : "MẤT BÁM - đưa về góc đã quét") + thermalNote
                    }
                }
            }
        }

        let currentEye = flipMat * pose * flipMat

        let updateLive = (currentPhase == .idle && frame % 3 == 0)
        var liveGeo: SCNGeometry?
        if updateLive {
            let live: [SIMD3<Float>] = samples.map {
                let p4 = pose * SIMD4($0.p, 1)
                return flip(SIMD3(p4.x, p4.y, p4.z))
            }
            liveGeo = cloud(live, UIColor(red: 0.22, green: 0.85, blue: 0.45, alpha: 0.85))
        }

        let now = CACurrentMediaTime()
        if currentPhase == .scanning && !isMeshing && mesher.hasDirtyChunks && (now - lastMeshFinishTime >= liveInterval) {
            let dirtyBatch = mesher.popDirtyChunkSnapshots(maxCount: 6)
            if !dirtyBatch.isEmpty {
                isMeshing = true
                let gen = scanGeneration
                meshQueue.async {
                    var built: [(id: Int, geo: SCNGeometry?, triCount: Int)] = []
                    built.reserveCapacity(dirtyBatch.count)
                    for item in dirtyBatch {
                        let mesh = TSDFMesher.extractMesh(from: item.snap, minWeight: 12, smoothPasses: 1, cellMap: &self.meshCellMap)
                        let geo = TSDFMesher.makeSceneGeometry(mesh, flip: { self.flip($0) }, alpha: 0.90)
                        built.append((item.id, geo, mesh.indices.count / 3))
                    }
                    DispatchQueue.main.async {
                        guard self.phase == .scanning else { return }
                        SCNTransaction.begin()
                        SCNTransaction.animationDuration = 0
                        self.liveNode.geometry = nil
                        for entry in built {
                            if let geo = entry.geo {
                                let node: SCNNode
                                if let existing = self.chunkNodes[entry.id] {
                                    node = existing
                                } else {
                                    let n = SCNNode()
                                    self.chunkContainer.addChildNode(n)
                                    self.chunkNodes[entry.id] = n
                                    node = n
                                }
                                node.geometry = geo
                            } else if let existing = self.chunkNodes[entry.id] {
                                existing.geometry = nil
                            }
                        }
                        SCNTransaction.commit()
                    }
                    self.queue.async {
                        if self.scanGeneration == gen {
                            for entry in built {
                                self.liveTriCount += entry.triCount - self.chunkTriCounts[entry.id]
                                self.chunkTriCounts[entry.id] = entry.triCount
                            }
                        }
                        self.lastMeshFinishTime = CACurrentMediaTime()
                        self.isMeshing = false
                    }
                }
            }
        }

        let frameCopy = frame
        DispatchQueue.main.async {
            self.arEye.camera?.fieldOfView = CGFloat(yfov)
            self.arEye.simdTransform = currentEye
            if updateLive {
                self.liveNode.geometry = liveGeo
                if self.status != message { self.status = message }
            } else if frameCopy % 3 == 0 {
                if self.status != message { self.status = message }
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

    private func scheduleRelocUpdate(samples: [Sample], pose: simd_float4x4, gen: Int) {
        isRelocBusy = true
        relocQueue.async { [weak self] in
            guard let self else { return }
            self.relocalizer.updateSurfaceAndAnchors(samples: samples, pose: pose)
            let count = self.relocalizer.lockedCount
            if let pts = self.relocalizer.consumeMarkerPositionsIfChanged() {
                let markerGeo = self.cloud(
                    pts.map { self.flip($0) },
                    UIColor.systemYellow,
                    minRadius: 4,
                    maxRadius: 7
                )
                DispatchQueue.main.async {
                    guard self.phase == .scanning else { return }
                    self.markerNode.geometry = markerGeo
                }
            }
            self.queue.async {
                if self.scanGeneration == gen {
                    self.lockedMarkerCount = count
                }
                self.isRelocBusy = false
            }
        }
    }

    private func scheduleRelocSearch(samples: [Sample], gen: Int) {
        isRelocBusy = true
        relocQueue.async { [weak self] in
            guard let self else { return }
            let cands = self.relocalizer.estimatePoses(from: samples)
            self.queue.async {
                if self.scanGeneration == gen && self.currentPhase == .scanning {
                    self.pendingRelocCandidates = cands
                }
                self.isRelocBusy = false
            }
        }
    }

    // Hybrid ICP (Hình học Point-to-Plane + Quang độ tiếp tuyến Y-plane) trên các khối 3mm O(1)
    private func align(_ samples: [Sample], initPose: simd_float4x4,
                       fx: Float, fy: Float, cx: Float, cy: Float, w: Int, h: Int,
                       hasGray: Bool, wideCapture: Bool = false) -> (rms: Float, pose: simd_float4x4, inlierRatio: Float)? {
        let gw = w / 4, gh = h / 4
        var ref = [ICPPoint?](repeating: nil, count: gw * gh)
        var zbuf = [Float](repeating: .greatestFiniteMagnitude, count: gw * gh)

        let chunkSpan = Float(TSDFMesher.chunkSize) * mesher.voxelSize // 0.048 m
        let halfSpan = chunkSpan * 0.5
        let cpa = TSDFMesher.chunksPerAxis

        func projectRef(using camPose: simd_float4x4) {
            for i in 0..<ref.count { ref[i] = nil; zbuf[i] = .greatestFiniteMagnitude }
            let toCam = camPose.inverse
            let camPos = SIMD3<Float>(camPose.columns.3.x, camPose.columns.3.y, camPose.columns.3.z)

            func projectBucket(_ list: [ICPPoint]) {
                for m in list {
                    if simd_dot(camPos - m.p, m.n) <= 0 { continue }
                    let q = toCam * SIMD4(m.p, 1)
                    guard q.z > 0.04 else { continue }
                    let u = Int((q.x * fx / q.z + cx) / 4), v = Int((q.y * fy / q.z + cy) / 4)
                    guard u >= 0 && v >= 0 && u < gw && v < gh else { continue }
                    let i = v * gw + u
                    if q.z < zbuf[i] { zbuf[i] = q.z; ref[i] = m }
                }
            }

            for b in 0..<TSDFMesher.totalChunks {
                let list = icpBuckets[b]
                if list.isEmpty { continue }
                let bcx = b % cpa
                let bcy = (b / cpa) % cpa
                let bcz = b / (cpa * cpa)
                let cc = icpOrigin + SIMD3<Float>(Float(bcx) + 0.5, Float(bcy) + 0.5, Float(bcz) + 0.5) * chunkSpan
                let qc = toCam * SIMD4(cc, 1)
                if qc.z < -halfSpan * 1.8 { continue }
                if qc.z > 0.05 {
                    if abs(qc.x) * fx > (cx + 28) * qc.z + chunkSpan * fx { continue }
                    if abs(qc.y) * fy > (cy + 28) * qc.z + chunkSpan * fy { continue }
                }
                projectBucket(list)
            }
            if !icpBuckets[TSDFMesher.totalChunks].isEmpty {
                projectBucket(icpBuckets[TSDFMesher.totalChunks])
            }
        }

        var t = initPose
        var rms: Float = 1
        var count = 0
        let totalIters = wideCapture ? 10 : 8
        let minPairs = wideCapture ? 100 : 80
        let maxRms: Float = wideCapture ? 0.0028 : 0.003
        let checkedCount = max(1, (samples.count + 3) / 4)
        let wPhoto: Double = 0.00018

        var A = [Double](repeating: 0, count: 42)
        var J = [Double](repeating: 0, count: 6)
        var Jp = [Double](repeating: 0, count: 6)
        var pairs: [(q: SIMD3<Float>, qc: SIMD3<Float>, m: ICPPoint, sampleIdx: Int)] = []
        pairs.reserveCapacity(checkedCount + 1)

        for iter in 0..<totalIters {
            if wideCapture {
                if iter == 0 || iter == 3 || iter == 6 { projectRef(using: t) }
            } else if iter == 0 || iter == 4 {
                projectRef(using: t)
            }
            let toCam = t.inverse
            let maxDist: Float = wideCapture
                ? (iter < 4 ? 0.045 : 0.014)
                : (iter < 3 ? 0.035 : 0.012)

            var center = SIMD3<Float>()
            pairs.removeAll(keepingCapacity: true)
            for j in stride(from: 0, to: samples.count, by: 4) {
                let q4 = t * SIMD4(samples[j].p, 1), n4 = t * SIMD4(samples[j].n, 0)
                let q = SIMD3(q4.x, q4.y, q4.z)
                let qc4 = toCam * SIMD4(q, 1)
                let qc = SIMD3(qc4.x, qc4.y, qc4.z)
                guard qc.z > 0.04 else { continue }
                let u = Int((qc.x * fx / qc.z + cx) / 4), v = Int((qc.y * fy / qc.z + cy) / 4)
                guard u >= 0 && v >= 0 && u < gw && v < gh else { continue }
                guard let m = ref[v * gw + u],
                      simd_distance(q, m.p) < maxDist,
                      simd_dot(SIMD3(n4.x, n4.y, n4.z), m.n) > 0.65 else { continue }
                pairs.append((q, qc, m, j))
                center += q
            }
            count = pairs.count
            guard count > minPairs else { return nil }
            center /= Float(count)

            for idx in 0..<42 { A[idx] = 0 }
            var err: Double = 0
            let usePhoto = hasGray && iter >= 2

            for pair in pairs {
                let q = pair.q
                let m = pair.m
                let c = simd_cross(q - center, m.n)
                J[0] = Double(c.x); J[1] = Double(c.y); J[2] = Double(c.z)
                J[3] = Double(m.n.x); J[4] = Double(m.n.y); J[5] = Double(m.n.z)
                let r = Double(simd_dot(q - m.p, m.n))
                err += r * r
                for a in 0..<6 {
                    let Ja = J[a]
                    let rowA = a * 7
                    for b in a..<6 { A[rowA + b] += Ja * J[b] }
                    A[rowA + 6] -= Ja * r
                }

                if usePhoto && m.gray > 0 {
                    let s = samples[pair.sampleIdx]
                    if abs(s.gx) + abs(s.gy) > 0.015 {
                        let rPhoto = s.gray - m.gray
                        if abs(rPhoto) < 0.22 {
                            let invZ = 1.0 / pair.qc.z
                            let gradCam = SIMD3<Float>(
                                s.gx * fx * invZ,
                                s.gy * fy * invZ,
                                -(s.gx * fx * pair.qc.x + s.gy * fy * pair.qc.y) * (invZ * invZ)
                            )
                            let g4 = t * SIMD4(gradCam, 0)
                            let gw = SIMD3<Float>(g4.x, g4.y, g4.z)
                            var gTan = gw - simd_dot(gw, m.n) * m.n
                            let gLen = simd_length(gTan)
                            if gLen > 1e-4 {
                                if gLen > 25.0 { gTan *= (25.0 / gLen) }
                                let negG = -gTan
                                let cP = simd_cross(q - center, negG)
                                Jp[0] = Double(cP.x); Jp[1] = Double(cP.y); Jp[2] = Double(cP.z)
                                Jp[3] = Double(negG.x); Jp[4] = Double(negG.y); Jp[5] = Double(negG.z)
                                let rp = Double(rPhoto)
                                for a in 0..<6 {
                                    let Jpa = Jp[a] * wPhoto
                                    let rowA = a * 7
                                    for b in a..<6 { A[rowA + b] += Jpa * Jp[b] }
                                    A[rowA + 6] -= Jpa * rp
                                }
                            }
                        }
                    }
                }
            }
            for a in 0..<6 {
                for b in 0..<a { A[a * 7 + b] = A[b * 7 + a] }
            }
            rms = Float((err / Double(count)).squareRoot())
            for i in 0..<6 {
                A[i * 7 + i] += 1e-6
                let pivot = A[i * 7 + i]
                for r in 0..<6 where r != i {
                    let f = A[r * 7 + i] / pivot
                    for c in i..<7 { A[r * 7 + c] -= f * A[i * 7 + c] }
                }
            }
            let x0 = Float(A[6] / A[0])
            let x1 = Float(A[13] / A[8])
            let x2 = Float(A[20] / A[16])
            let x3 = Float(A[27] / A[24])
            let x4 = Float(A[34] / A[32])
            let x5 = Float(A[41] / A[40])
            let rot = SIMD3(x0, x1, x2), angle = simd_length(rot)
            let q = angle > 1e-7 ? simd_quatf(angle: angle, axis: rot / angle) : simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
            var d = simd_float4x4(q)
            d.columns.3 = SIMD4(center - q.act(center) + SIMD3(x3, x4, x5), 1)
            t = d * t
        }
        guard rms < maxRms else { return nil }
        let inlierRatio = Float(count) / Float(checkedCount)
        return (rms, t, inlierRatio)
    }

    private func fuse(_ samples: [Sample], updateModel: Bool) {
        if !icpOriginReady && !samples.isEmpty {
            var sum = SIMD3<Float>()
            for s in samples {
                let p4 = pose * SIMD4(s.p, 1)
                sum += SIMD3(p4.x, p4.y, p4.z)
            }
            let center = sum / Float(samples.count)
            icpOrigin = center - SIMD3<Float>(repeating: Float(mesher.n) * mesher.voxelSize * 0.5)
            icpOriginReady = true
        }

        let chunkSpan = Float(TSDFMesher.chunkSize) * mesher.voxelSize
        let cpa = TSDFMesher.chunksPerAxis
        let overflowIdx = TSDFMesher.totalChunks

        if updateModel {
            for j in stride(from: 0, to: samples.count, by: 2) {
                let s = samples[j]
                let p4 = pose * SIMD4(s.p, 1), n4 = pose * SIMD4(s.n, 0)
                let p = SIMD3(p4.x, p4.y, p4.z)
                let n = SIMD3(n4.x, n4.y, n4.z)
                let key = SIMD3<Int32>(Int32(floor(p.x * 1000)), Int32(floor(p.y * 1000)), Int32(floor(p.z * 1000)))
                if var v = model[key] {
                    if v.c < 50 {
                        v.p += p; v.n += n; v.c += 1
                        model[key] = v
                    }
                } else if model.count < maxModelPoints {
                    model[key] = Voxel(p: p, n: n, c: 1)
                }
            }
        }

        if icpCount < maxICPPoints {
            for s in samples {
                if icpCount >= maxICPPoints { break }
                let p4 = pose * SIMD4(s.p, 1)
                let p = SIMD3(p4.x, p4.y, p4.z)
                let ik = SIMD3<Int32>(Int32(floor(p.x * 333)), Int32(floor(p.y * 333)), Int32(floor(p.z * 333)))
                if icpKeys.insert(ik).inserted {
                    let n4 = pose * SIMD4(s.n, 0)
                    let n = SIMD3(n4.x, n4.y, n4.z)
                    let cx = Int(floor((p.x - icpOrigin.x) / chunkSpan))
                    let cy = Int(floor((p.y - icpOrigin.y) / chunkSpan))
                    let cz = Int(floor((p.z - icpOrigin.z) / chunkSpan))
                    let bIdx = (cx >= 0 && cx < cpa && cy >= 0 && cy < cpa && cz >= 0 && cz < cpa)
                        ? ((cz * cpa + cy) * cpa + cx)
                        : overflowIdx
                    icpBuckets[bIdx].append(ICPPoint(p: p, n: n, gray: s.gray))
                    icpSum += p
                    icpCount += 1
                }
            }
        }
    }

    private func flip(_ p: SIMD3<Float>) -> SIMD3<Float> { SIMD3(p.x, -p.y, -p.z) }

    private func cloud(_ pts: [SIMD3<Float>], _ color: UIColor,
                       minRadius: CGFloat = 1, maxRadius: CGFloat = 4) -> SCNGeometry? {
        if pts.isEmpty { return nil }
        let src = SCNGeometrySource(vertices: pts.map { SCNVector3($0.x, $0.y, $0.z) })
        let el = SCNGeometryElement(indices: (0..<Int32(pts.count)).map { $0 }, primitiveType: .point)
        el.pointSize = 0.001
        el.minimumPointScreenSpaceRadius = minRadius
        el.maximumPointScreenSpaceRadius = maxRadius
        let g = SCNGeometry(sources: [src], elements: [el])
        g.firstMaterial?.lightingModel = .constant
        g.firstMaterial?.diffuse.contents = color
        return g
    }

    private func write(_ f: Format, name: String, silent: Bool = false) {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

        if f == .stl || f == .obj {
            if lastMesh.indices.isEmpty {
                lastMesh = TSDFMesher.removeSmallIslands(mesher.extractMesh(minWeight: 12, smoothPasses: 2))
            }
            guard !lastMesh.indices.isEmpty else {
                if !silent {
                    DispatchQueue.main.async { self.status = "Chưa có mesh để xuất" }
                }
                return
            }
            let ext = (f == .stl) ? "stl" : "obj"
            let data = (f == .stl) ? TSDFMesher.encodeSTL(lastMesh) : TSDFMesher.encodeOBJ(lastMesh)
            let url = dir.appendingPathComponent("\(name)_\(Int(Date().timeIntervalSince1970)).\(ext)")
            do {
                try data.write(to: url)
                let triCount = lastMesh.indices.count / 3
                if !silent {
                    DispatchQueue.main.async { self.file = url; self.status = "Đã lưu \(triCount) mặt" }
                }
            } catch {
                if !silent {
                    DispatchQueue.main.async { self.status = "Lỗi lưu file" }
                }
            }
            return
        }

        let pts = model.values.filter { $0.c >= 3 }.map { ($0.p / $0.c * 1000, simd_normalize($0.n)) }
        guard !pts.isEmpty else { return }
        let ext: String
        switch f {
        case .plyBinary, .plyText: ext = "ply"
        case .xyz: ext = "xyz"
        case .asc: ext = "asc"
        case .stl, .obj: ext = "obj"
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
                text += "\(p.x) \(p.y) \(p.z)\n"
            }
        }
        data.append(Data(text.utf8))
        let url = dir.appendingPathComponent("\(name)_\(Int(Date().timeIntervalSince1970)).\(ext)")
        do {
            try data.write(to: url)
            if !silent {
                DispatchQueue.main.async { self.file = url; self.status = "Đã lưu \(pts.count) điểm" }
            }
        } catch {
            if !silent {
                DispatchQueue.main.async { self.status = "Lỗi lưu file" }
            }
        }
    }
}
