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

struct ContentView: View {
    @StateObject private var s = Scanner()
    @State private var confirmDelete = false

    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                Color.black
                if s.phase == .finished {
                    ModelInspectView(scene: s.scene, pointOfView: s.inspectEye, lassoMode: s.isLassoMode) { pts, size, cam in
                        s.applyLasso(pts, size, cam)
                    }
                    VStack(spacing: 6) {
                        HStack(spacing: 8) {
                            Picker("Chế độ", selection: $s.isLassoMode) {
                                Text("Xoay 3D").tag(false)
                                Text("Khoanh chọn").tag(true)
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 190)
                            Spacer()
                            Button("Hoàn tác") { s.undoEdit() }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(!s.canUndo || s.isEditing)
                        }
                        if s.isLassoMode {
                            HStack(spacing: 8) {
                                Button(s.lassoFrontOnly ? "Mặt trước" : "Xuyên thấu") { s.lassoFrontOnly.toggle() }
                                Button(s.lassoSubtract ? "− Trừ" : "+ Cộng") { s.lassoSubtract.toggle() }
                                if s.selectedCount > 0 {
                                    Button("Bỏ chọn") { s.clearSelection() }
                                }
                                Spacer()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        Spacer()
                    }
                    .padding(8)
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
                HStack(spacing: 10) {
                    Menu("Xóa nhiễu") {
                        Button("Xóa vùng chọn") { s.deleteSelectedRegion(keepOnly: false) }
                        Button("Giữ vùng chọn (xóa ngoài)") { s.deleteSelectedRegion(keepOnly: true) }
                        Button("Tự dọn mảnh nhiễu rời") { s.cleanIsolatedNoise() }
                    }
                    Menu("Làm kín") {
                        Button("Vá lỗ vùng chọn") { s.fillMeshHoles(selectedOnly: true) }
                        Button("Tự vá các lỗ nhỏ") { s.fillMeshHoles(selectedOnly: false) }
                    }
                    Menu("Chỉnh hình học") {
                        Button("Mặt phẳng") { s.applyGeometryTool(.plane) }
                        Button("Đường thẳng / Cạnh") { s.applyGeometryTool(.line) }
                        Button("Mặt cong (làm mượt)") { s.applyGeometryTool(.curve) }
                        Button("Hình tròn (lỗ / viền)") { s.applyGeometryTool(.circle) }
                        Button("Hình trụ (mặt ống)") { s.applyGeometryTool(.cylinder) }
                        Button("Hình cầu") { s.applyGeometryTool(.sphere) }
                    }
                }
                .buttonStyle(.bordered)
                .disabled(s.isEditing)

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

final class LassoOverlayUIView: UIView {
    var onFinish: (([CGPoint]) -> Void)?
    private var points: [CGPoint] = []
    private let shape = CAShapeLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        shape.strokeColor = UIColor(red: 1.0, green: 0.62, blue: 0.18, alpha: 1.0).cgColor
        shape.fillColor = UIColor(red: 1.0, green: 0.62, blue: 0.18, alpha: 0.15).cgColor
        shape.lineWidth = 2
        shape.lineJoin = .round
        shape.lineDashPattern = [6, 4]
        layer.addSublayer(shape)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func redraw() {
        guard let first = points.first else { shape.path = nil; return }
        let path = UIBezierPath()
        path.move(to: first)
        for p in points.dropFirst() { path.addLine(to: p) }
        path.close()
        shape.path = path.cgPath
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = touches.first else { return }
        points = [t.location(in: self)]
        redraw()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = touches.first else { return }
        let p = t.location(in: self)
        if let last = points.last, hypot(p.x - last.x, p.y - last.y) < 2 { return }
        points.append(p)
        redraw()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        let pts = points
        points = []
        redraw()
        if pts.count >= 4 { onFinish?(pts) }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        points = []
        redraw()
    }
}

final class InspectHostView: UIView {
    let scnView = SCNView()
    let lasso = LassoOverlayUIView()
    var onLasso: (([CGPoint], CGSize, CameraProjection) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        scnView.backgroundColor = UIColor(white: 0.08, alpha: 1.0)
        scnView.autoenablesDefaultLighting = false
        addSubview(scnView)
        addSubview(lasso)
        lasso.onFinish = { [weak self] pts in self?.finishLasso(pts) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        scnView.frame = bounds
        lasso.frame = bounds
    }

    private func finishLasso(_ pts: [CGPoint]) {
        guard let pov = scnView.pointOfView else { return }
        let camWorld = pov.presentation.simdWorldTransform
        func proj(_ c: SIMD3<Float>) -> CGPoint {
            let w = camWorld * SIMD4<Float>(c, 1)
            let p = scnView.projectPoint(SCNVector3(w.x, w.y, w.z))
            return CGPoint(x: CGFloat(p.x), y: CGFloat(p.y))
        }
        let p0 = proj(SIMD3<Float>(0, 0, -1))
        let px = proj(SIMD3<Float>(0.2, 0, -1))
        let py = proj(SIMD3<Float>(0, 0.2, -1))
        let cam = CameraProjection(
            viewMat: camWorld.inverse,
            cx: Float(p0.x), cy: Float(p0.y),
            fx: Float(px.x - p0.x) / 0.2,
            fy: Float(py.y - p0.y) / 0.2
        )
        onLasso?(pts, bounds.size, cam)
    }
}

struct ModelInspectView: UIViewRepresentable {
    let scene: SCNScene
    let pointOfView: SCNNode
    let lassoMode: Bool
    let onLasso: ([CGPoint], CGSize, CameraProjection) -> Void

    func makeUIView(context: Context) -> InspectHostView {
        let v = InspectHostView()
        v.scnView.scene = scene
        v.scnView.pointOfView = pointOfView
        v.scnView.allowsCameraControl = !lassoMode
        v.lasso.isUserInteractionEnabled = lassoMode
        v.onLasso = onLasso
        return v
    }

    func updateUIView(_ v: InspectHostView, context: Context) {
        v.scnView.allowsCameraControl = !lassoMode
        v.lasso.isUserInteractionEnabled = lassoMode
        v.onLasso = onLasso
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
struct Sample { var p: SIMD3<Float>; var n: SIMD3<Float> }

final class Scanner: NSObject, ObservableObject, AVCaptureDepthDataOutputDelegate {
    @Published var depth: Float = 450
    @Published var phase: ScanPhase = .idle
    @Published var status = "Đang mở camera..."
    @Published var file: URL?
    @Published var isLassoMode = false
    @Published var lassoFrontOnly = true
    @Published var lassoSubtract = false
    @Published var selectedCount = 0
    @Published var canUndo = false
    @Published var isEditing = false

    private var meshOffsetScn = SIMD3<Float>()
    private var selectedVertices = Set<Int>()
    private var undoStack: [MeshData] = []
    private var meshEdited = false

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

    private var model: [SIMD3<Int32>: Voxel] = [:]
    private var icpBlocks: [SIMD3<Int32>: [Sample]] = [:]
    private var icpKeys = Set<SIMD3<Int32>>()
    private var modelSum = SIMD3<Float>()
    private var pose = matrix_identity_float4x4
    private var lastKeyframePose = matrix_identity_float4x4
    private var keyframeCount = 0
    private var lastQuat: simd_quatf?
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

    func startScan() {
        guard phase == .idle else { return }
        let chosenDepth = depth
        phase = .scanning
        file = nil
        isLassoMode = false
        selectedCount = 0
        canUndo = false
        isEditing = false

        queue.async {
            self.scanGeneration += 1
            self.currentDepthLimit = chosenDepth
            self.currentPhase = .scanning
            self.model = [:]
            self.model.reserveCapacity(262144)
            self.icpBlocks = [:]
            self.icpBlocks.reserveCapacity(1024)
            self.icpKeys = []
            self.icpKeys.reserveCapacity(131072)
            self.modelSum = SIMD3<Float>()
            self.mesher.reset()
            self.lastMesh = MeshData()
            self.isMeshing = false
            self.selectedVertices = []
            self.undoStack = []
            self.meshEdited = false
            self.pose = matrix_identity_float4x4
            self.lastKeyframePose = matrix_identity_float4x4
            self.keyframeCount = 0
            self.lastQuat = self.currentQuat()

            DispatchQueue.main.async {
                self.liveNode.geometry = nil
                self.modelNode.geometry = nil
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
                self.status = "Đang hoàn thiện mesh..."
            }

            self.meshQueue.async {
                let finalMesh = snap.map { TSDFMesher.extractMesh(from: $0, minWeight: 14, smoothPasses: 3, filterDust: true) } ?? MeshData()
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
                    self.status = triCount > 0 ? "Hoàn tất: \(triCount) mặt" : "Chưa thu được bề mặt"
                }
                self.queue.async {
                    if self.scanGeneration == gen {
                        self.lastMesh = finalMesh
                        self.meshOffsetScn = -centerScn
                        self.selectedVertices = []
                        self.undoStack = []
                        self.meshEdited = false
                        self.write(.plyBinary, name: "goc")
                    }
                }
            }
        }
    }

    func reset() {
        phase = .idle
        file = nil
        isLassoMode = false
        selectedCount = 0
        canUndo = false
        isEditing = false
        queue.async {
            self.scanGeneration += 1
            self.currentPhase = .idle
            self.model = [:]
            self.model.reserveCapacity(262144)
            self.icpBlocks = [:]
            self.icpBlocks.reserveCapacity(1024)
            self.icpKeys = []
            self.icpKeys.reserveCapacity(131072)
            self.modelSum = SIMD3<Float>()
            self.mesher.reset()
            self.lastMesh = MeshData()
            self.isMeshing = false
            self.selectedVertices = []
            self.undoStack = []
            self.meshEdited = false
            self.pose = matrix_identity_float4x4
            self.lastKeyframePose = matrix_identity_float4x4
            self.keyframeCount = 0
            self.lastQuat = self.currentQuat()
            DispatchQueue.main.async {
                self.liveNode.geometry = nil
                self.modelNode.geometry = nil
                self.arEye.simdTransform = matrix_identity_float4x4
                self.inspectEye.position = SCNVector3(0, 0, 0.35)
                self.status = "Sẵn sàng quét"
            }
        }
    }

    func export(_ f: Format) { queue.async { self.write(f, name: "scan") } }

    // MARK: - Hậu kỳ mesh (chạy trên queue để đồng bộ với lastMesh)

    private func runEdit(_ label: String, _ work: @escaping () -> Void) {
        guard phase == .finished, !isEditing else { return }
        isEditing = true
        status = label
        queue.async { work() }
    }

    private func pushUndo() {
        undoStack.append(lastMesh)
        if undoStack.count > 8 { undoStack.removeFirst() }
    }

    private func publishEdit(_ msg: String) {
        let mesh = lastMesh
        let sel = selectedVertices
        let offset = meshOffsetScn
        let mask = MeshEditor.selectedTriangleMask(mesh: mesh, selectedVertices: sel)
        let geo = TSDFMesher.makeSceneGeometry(mesh, flip: { self.flip($0) }, offset: offset,
                                               alpha: 1.0, selectedTriangles: mask)
        let count = sel.count
        let undo = !undoStack.isEmpty
        DispatchQueue.main.async {
            self.isEditing = false
            guard self.phase == .finished else { return }
            self.modelNode.geometry = geo
            self.selectedCount = count
            self.canUndo = undo
            self.status = msg
            self.file = nil
        }
    }

    func applyLasso(_ pts: [CGPoint], _ size: CGSize, _ cam: CameraProjection) {
        let front = lassoFrontOnly, sub = lassoSubtract
        runEdit("Đang chọn...") {
            self.selectedVertices = MeshEditor.lassoSelect(
                mesh: self.lastMesh, lasso: pts, viewport: size, cam: cam,
                flip: { self.flip($0) }, offsetScn: self.meshOffsetScn,
                frontOnly: front, subtract: sub, current: self.selectedVertices)
            self.publishEdit("Đã chọn \(self.selectedVertices.count) điểm")
        }
    }

    func clearSelection() {
        runEdit("Đang bỏ chọn...") {
            self.selectedVertices = []
            self.publishEdit("Đã bỏ chọn")
        }
    }

    func undoEdit() {
        runEdit("Đang hoàn tác...") {
            guard let prev = self.undoStack.popLast() else {
                self.publishEdit("Không còn bước để hoàn tác")
                return
            }
            self.lastMesh = prev
            self.selectedVertices = []
            self.meshEdited = !self.undoStack.isEmpty
            self.publishEdit("Đã hoàn tác: \(prev.indices.count / 3) mặt")
        }
    }

    func deleteSelectedRegion(keepOnly: Bool) {
        runEdit("Đang xóa...") {
            guard !self.selectedVertices.isEmpty else {
                self.publishEdit("Hãy khoanh chọn vùng trước")
                return
            }
            let (m, removed) = MeshEditor.deleteSelection(self.lastMesh, selectedVertices: self.selectedVertices,
                                                         keepSelectedOnly: keepOnly)
            if removed > 0 {
                self.pushUndo()
                self.lastMesh = m
                self.meshEdited = true
            }
            self.selectedVertices = []
            self.publishEdit("Đã xóa \(removed) mặt, còn \(self.lastMesh.indices.count / 3) mặt")
        }
    }

    func cleanIsolatedNoise() {
        runEdit("Đang dọn nhiễu rời...") {
            let (m, removed) = MeshEditor.removeIsolatedNoise(self.lastMesh)
            if removed > 0 {
                self.pushUndo()
                self.lastMesh = m
                self.meshEdited = true
                self.selectedVertices = []
            }
            self.publishEdit(removed > 0 ? "Đã dọn \(removed) mặt nhiễu rời" : "Không có mảnh nhiễu rời")
        }
    }

    func fillMeshHoles(selectedOnly: Bool) {
        runEdit("Đang vá lỗ...") {
            if selectedOnly && self.selectedVertices.isEmpty {
                self.publishEdit("Hãy khoanh chọn quanh lỗ cần vá")
                return
            }
            let sel: Set<Int> = selectedOnly ? self.selectedVertices : []
            let (m, filled) = MeshEditor.fillHoles(self.lastMesh, selectedVertices: sel)
            if filled > 0 {
                self.pushUndo()
                self.lastMesh = m
                self.meshEdited = true
                self.selectedVertices = []
            }
            self.publishEdit(filled > 0 ? "Đã vá \(filled) lỗ" : "Không tìm thấy lỗ phù hợp")
        }
    }

    func applyGeometryTool(_ kind: GeometryToolKind) {
        runEdit("Đang khớp hình học...") {
            guard !self.selectedVertices.isEmpty else {
                self.publishEdit("Hãy khoanh chọn vùng trước")
                return
            }
            guard let result = MeshEditor.apply(kind, mesh: self.lastMesh, selected: self.selectedVertices) else {
                self.publishEdit("Không khớp được - chọn vùng rõ hơn")
                return
            }
            let (m, msg) = result
            self.pushUndo()
            self.lastMesh = m
            self.meshEdited = true
            self.publishEdit(msg)
        }
    }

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
        let hi = currentDepthLimit / 1000

        func depthAt(_ x: Int, _ y: Int) -> Float {
            base.advanced(by: y * row).assumingMemoryBound(to: Float32.self)[x]
        }
        func point(_ x: Int, _ y: Int, _ z: Float) -> SIMD3<Float> {
            SIMD3((Float(x) - cx) * z / fx, (Float(y) - cy) * z / fy, z)
        }

        var samples: [Sample] = []
        for y in stride(from: 2, to: h - 2, by: 2) {
            for x in stride(from: 2, to: w - 2, by: 2) {
                let z = depthAt(x, y)
                guard z > lo, z < hi else { continue }
                let a = depthAt(x - 2, y), b = depthAt(x + 2, y), c = depthAt(x, y - 2), d = depthAt(x, y + 2)
                guard abs(a - z) < 0.0040, abs(b - z) < 0.0040, abs(c - z) < 0.0040, abs(d - z) < 0.0040 else { continue }
                // Luật hở 2 mm: bỏ điểm nằm trên vách sâu >= 2 mm một phía (không phải dốc phẳng)
                if max(abs(a - z), abs(b - z)) >= 0.0020 && abs(a + b - 2.0 * z) >= 0.0018 { continue }
                if max(abs(c - z), abs(d - z)) >= 0.0020 && abs(c + d - 2.0 * z) >= 0.0018 { continue }
                var zAvg = z, zW: Float = 1.0
                if abs(a - z) < 0.0016 { zAvg += a; zW += 1.0 }
                if abs(b - z) < 0.0016 { zAvg += b; zW += 1.0 }
                if abs(c - z) < 0.0016 { zAvg += c; zW += 1.0 }
                if abs(d - z) < 0.0016 { zAvg += d; zW += 1.0 }
                let p = point(x, y, zAvg / zW)
                guard abs(p.x) < 0.125, abs(p.y) < 0.125 else { continue }
                var n = simd_normalize(simd_cross(point(x + 2, y, b) - point(x - 2, y, a),
                                                  point(x, y + 2, d) - point(x, y - 2, c)))
                if simd_dot(n, p) > 0 { n = -n }
                if -simd_dot(n, simd_normalize(p)) > 0.34 { samples.append(Sample(p: p, n: n)) }
            }
        }

        var message = model.isEmpty
            ? "Xem trước: \(samples.count) điểm"
            : "Đã dừng: \(lastMesh.indices.count / 3) mặt"

        if currentPhase == .scanning && samples.count > 300 {
            let qNow = currentQuat()
            if model.isEmpty {
                fuse(samples)
                mesher.integrate(samples: samples, pose: pose)
                lastKeyframePose = pose
                keyframeCount = 1
                lastQuat = qNow
                message = "Đang quét: \(model.count) điểm"
            } else {
                let pred = predictedPose(qNow: qNow)
                let rotDiff = simd_length(SIMD3(
                    pred.columns.0.x - pose.columns.0.x,
                    pred.columns.0.y - pose.columns.0.y,
                    pred.columns.0.z - pose.columns.0.z
                ))
                let rms = align(samples, initPose: pred, prevPose: pose, fx: fx, fy: fy, cx: cx, cy: cy, w: w, h: h)
                    ?? (rotDiff > 0.02 ? align(samples, initPose: pose, prevPose: pose, fx: fx, fy: fy, cx: cx, cy: cy, w: w, h: h) : nil)
                if let rms {
                    lastQuat = qNow
                    let kfRot = rotationAngle(lastKeyframePose, pose)
                    let kfTrans = simd_distance(
                        SIMD3(lastKeyframePose.columns.3.x, lastKeyframePose.columns.3.y, lastKeyframePose.columns.3.z),
                        SIMD3(pose.columns.3.x, pose.columns.3.y, pose.columns.3.z)
                    )
                    let isKeyframe = keyframeCount < 8 || kfRot >= 0.014 || kfTrans >= 0.0015
                    if isKeyframe && rms < 0.0027 {
                        fuse(samples)
                        mesher.integrate(samples: samples, pose: pose)
                        lastKeyframePose = pose
                        keyframeCount += 1
                    }
                    message = "Đang quét: \(lastMesh.indices.count / 3) mặt"
                } else {
                    message = "MẤT BÁM - xoay chậm lại về vị trí cũ"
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

        if currentPhase == .scanning && !isMeshing && frame % 6 == 0, let snap = mesher.makeSnapshot(downsample: 2) {
            isMeshing = true
            let gen = scanGeneration
            meshQueue.async {
                let mesh = TSDFMesher.extractMesh(from: snap, minWeight: 12, smoothPasses: 1, filterDust: false)
                let geo = TSDFMesher.makeSceneGeometry(mesh, flip: { self.flip($0) }, alpha: 0.90)
                DispatchQueue.main.async {
                    guard self.phase == .scanning else { return }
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

    private func rotationAngle(_ a: simd_float4x4, _ b: simd_float4x4) -> Float {
        let trace = a.columns.0.x * b.columns.0.x + a.columns.0.y * b.columns.0.y + a.columns.0.z * b.columns.0.z
                  + a.columns.1.x * b.columns.1.x + a.columns.1.y * b.columns.1.y + a.columns.1.z * b.columns.1.z
                  + a.columns.2.x * b.columns.2.x + a.columns.2.y * b.columns.2.y + a.columns.2.z * b.columns.2.z
        return acos(max(-1.0, min(1.0, (trace - 1.0) * 0.5)))
    }

    // ICP point-to-plane coarse-to-fine trên tập điểm tham chiếu 3mm
    private func align(_ samples: [Sample], initPose: simd_float4x4, prevPose: simd_float4x4,
                       fx: Float, fy: Float, cx: Float, cy: Float, w: Int, h: Int) -> Float? {
        let gw = w / 4, gh = h / 4
        var ref = [Sample?](repeating: nil, count: gw * gh)
        var zbuf = [Float](repeating: .greatestFiniteMagnitude, count: gw * gh)

        func projectRef(using camPose: simd_float4x4) {
            for i in 0..<ref.count { ref[i] = nil; zbuf[i] = .greatestFiniteMagnitude }
            let toCam = camPose.inverse
            let camFwd = SIMD3(camPose.columns.2.x, camPose.columns.2.y, camPose.columns.2.z)
            let tanHalfX = Float(w) / (2.0 * fx) + 0.12
            let tanHalfY = Float(h) / (2.0 * fy) + 0.12
            for (bk, block) in icpBlocks {
                let bc = SIMD3<Float>(Float(bk.x * 8 + 4), Float(bk.y * 8 + 4), Float(bk.z * 8 + 4)) / 333.0
                let qbc = toCam * SIMD4(bc, 1)
                guard qbc.z > 0.03,
                      abs(qbc.x) < qbc.z * tanHalfX + 0.035,
                      abs(qbc.y) < qbc.z * tanHalfY + 0.035 else { continue }
                for m in block {
                    guard simd_dot(camFwd, m.n) < 0.25 else { continue }
                    let q = toCam * SIMD4(m.p, 1)
                    guard q.z > 0.05 else { continue }
                    let u = Int((q.x * fx / q.z + cx) / 4), v = Int((q.y * fy / q.z + cy) / 4)
                    guard u >= 0 && v >= 0 && u < gw && v < gh else { continue }
                    let i = v * gw + u
                    if q.z < zbuf[i] { zbuf[i] = q.z; ref[i] = m }
                }
            }
        }

        var t = initPose
        var rms: Float = 1
        var count = 0
        for iter in 0..<8 {
            if iter == 0 || iter == 4 { projectRef(using: t) }
            let toCam = t.inverse
            let maxDist: Float = iter < 3 ? 0.035 : 0.012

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
        let dAngle = rotationAngle(prevPose, t)
        let dTrans = simd_distance(
            SIMD3(prevPose.columns.3.x, prevPose.columns.3.y, prevPose.columns.3.z),
            SIMD3(t.columns.3.x, t.columns.3.y, t.columns.3.z)
        )
        guard dAngle <= 0.16 && dTrans <= 0.025 else { return nil }
        pose = t
        return rms
    }

    private func fuse(_ samples: [Sample]) {
        for s in samples {
            let p4 = pose * SIMD4(s.p, 1), n4 = pose * SIMD4(s.n, 0)
            let p = SIMD3(p4.x, p4.y, p4.z)
            let n = SIMD3(n4.x, n4.y, n4.z)
            let key = SIMD3<Int32>(Int32(floor(p.x * 1000)), Int32(floor(p.y * 1000)), Int32(floor(p.z * 1000)))
            var v = model[key] ?? Voxel()
            if v.c == 0 { modelSum += p }
            if v.c < 50 { v.p += p; v.n += n; v.c += 1 }
            model[key] = v

            let ik = SIMD3<Int32>(Int32(floor(p.x * 333)), Int32(floor(p.y * 333)), Int32(floor(p.z * 333)))
            if icpKeys.insert(ik).inserted {
                let bk = SIMD3<Int32>(ik.x >> 3, ik.y >> 3, ik.z >> 3)
                icpBlocks[bk, default: []].append(Sample(p: p, n: n))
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

        if f == .stl || f == .obj {
            if lastMesh.indices.isEmpty {
                lastMesh = mesher.extractMesh(minWeight: 12, smoothPasses: 2)
            }
            guard !lastMesh.indices.isEmpty else {
                DispatchQueue.main.async { self.status = "Chưa có mesh để xuất" }
                return
            }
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

        let pts: [(SIMD3<Float>, SIMD3<Float>)]
        if name != "goc" && meshEdited && !lastMesh.vertices.isEmpty {
            pts = zip(lastMesh.vertices, lastMesh.normals).map { ($0 * 1000, $1) }
        } else {
            pts = model.values.filter { $0.c >= 3 }.map { ($0.p / $0.c * 1000, simd_normalize($0.n)) }
        }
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
            DispatchQueue.main.async { self.file = url; self.status = "Đã lưu \(pts.count) điểm" }
        } catch {
            DispatchQueue.main.async { self.status = "Lỗi lưu file" }
        }
    }
}
