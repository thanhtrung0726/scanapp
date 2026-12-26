import SwiftUI
import SceneKit
import UIKit
import simd

@inline(__always)
func meshFlip(_ p: SIMD3<Float>) -> SIMD3<Float> {
    SIMD3<Float>(p.x, -p.y, -p.z)
}

func computeBoundsCenterAndEyeZ(_ points: [SIMD3<Float>]) -> (centerScn: SIMD3<Float>, eyeZ: Float) {
    var minP = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
    var maxP = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
    var validCount = 0
    for p in points {
        let fp = meshFlip(p)
        guard fp.x.isFinite && fp.y.isFinite && fp.z.isFinite else { continue }
        minP = simd_min(minP, fp)
        maxP = simd_max(maxP, fp)
        validCount += 1
    }
    guard validCount > 0 else { return (SIMD3<Float>(), 0.35) }
    let center = (minP + maxP) * 0.5
    var maxR2: Float = 0
    for p in points {
        let fp = meshFlip(p)
        guard fp.x.isFinite && fp.y.isFinite && fp.z.isFinite else { continue }
        let d = fp - center
        let r2 = simd_length_squared(d)
        if r2.isFinite && r2 > maxR2 { maxR2 = r2 }
    }
    let eyeZ = max(0.28, min(3.5, sqrt(maxR2) * 2.4))
    return (center, eyeZ)
}

let studioBGColor = UIColor(red: 0.11, green: 0.12, blue: 0.15, alpha: 1.0)

func makeStudioScene(eyePosition: SCNVector3 = SCNVector3(0, 0, 0.35)) -> (SCNScene, SCNNode) {
    let scene = SCNScene()
    scene.background.contents = studioBGColor

    let ambNode = SCNNode()
    let amb = SCNLight()
    amb.type = .ambient
    amb.intensity = 550
    ambNode.light = amb
    scene.rootNode.addChildNode(ambNode)

    let topNode = SCNNode()
    let top = SCNLight()
    top.type = .directional
    top.intensity = 750
    topNode.light = top
    topNode.eulerAngles = SCNVector3(-0.6, 0.4, 0)
    scene.rootNode.addChildNode(topNode)

    let backNode = SCNNode()
    let back = SCNLight()
    back.type = .directional
    back.intensity = 400
    backNode.light = back
    backNode.eulerAngles = SCNVector3(0.7, -2.5, 0)
    scene.rootNode.addChildNode(backNode)

    let eye = SCNNode()
    eye.camera = SCNCamera()
    eye.camera?.zNear = 0.002
    eye.camera?.zFar = 20.0
    eye.camera?.automaticallyAdjustsZRange = true
    let headLight = SCNLight()
    headLight.type = .directional
    headLight.intensity = 450
    eye.light = headLight
    eye.position = eyePosition
    scene.rootNode.addChildNode(eye)

    return (scene, eye)
}

private func makeSphereMarkerNode(atScnPos pos: SCNVector3, color: UIColor, radius: CGFloat) -> SCNNode {
    let sphere = SCNSphere(radius: radius)
    let mat = SCNMaterial()
    mat.lightingModel = .constant
    mat.diffuse.contents = color
    sphere.materials = [mat]
    let node = SCNNode(geometry: sphere)
    node.position = pos
    return node
}

final class InteractiveSCNProxy {
    weak var scnView: SCNView?

    var viewBounds: CGSize {
        scnView?.bounds.size ?? .zero
    }

    func projectPoint(_ scnPos: SIMD3<Float>) -> CGPoint? {
        guard let v = scnView else { return nil }
        let p = v.projectPoint(SCNVector3(scnPos.x, scnPos.y, scnPos.z))
        guard p.z >= 0.0 && p.z <= 1.0 && p.x.isFinite && p.y.isFinite else { return nil }
        return CGPoint(x: CGFloat(p.x), y: CGFloat(p.y))
    }

    func currentCameraTransform() -> simd_float4x4? {
        scnView?.pointOfView?.simdTransform
    }

    func resetCamera(to pov: SCNNode) {
        guard let v = scnView else { return }
        v.pointOfView = pov
        v.defaultCameraController.target = SCNVector3Zero
        v.defaultCameraController.pointOfView = pov
        v.setNeedsDisplay()
    }
}

final class SafeSCNView: SCNView {
    weak var appliedScene: SCNScene?
    weak var pendingScene: SCNScene?
    weak var pendingPOV: SCNNode?

    func applyPendingSceneIfReady() {
        guard window != nil, bounds.width > 1, bounds.height > 1 else { return }
        guard let targetScene = pendingScene else { return }
        guard appliedScene !== targetScene else {
            pendingScene = nil
            pendingPOV = nil
            return
        }
        let targetPOV = pendingPOV
        self.scene = targetScene
        if let pov = targetPOV {
            self.pointOfView = pov
        }
        self.defaultCameraController.target = SCNVector3Zero
        if let pov = targetPOV {
            self.defaultCameraController.pointOfView = pov
        }
        self.appliedScene = targetScene
        self.pendingScene = nil
        self.pendingPOV = nil
        self.setNeedsDisplay()
        DispatchQueue.main.async { [weak self] in
            self?.setNeedsDisplay()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        applyPendingSceneIfReady()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        applyPendingSceneIfReady()
    }
}

struct InteractiveSCNView: UIViewRepresentable {
    let scene: SCNScene
    let pointOfView: SCNNode
    let allowCameraControl: Bool
    let proxy: InteractiveSCNProxy?
    let onTapWorld: ((SCNVector3) -> Void)?

    init(scene: SCNScene,
         pointOfView: SCNNode,
         allowCameraControl: Bool,
         proxy: InteractiveSCNProxy? = nil,
         onTapWorld: ((SCNVector3) -> Void)? = nil) {
        self.scene = scene
        self.pointOfView = pointOfView
        self.allowCameraControl = allowCameraControl
        self.proxy = proxy
        self.onTapWorld = onTapWorld
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> SafeSCNView {
        // Khung khởi tạo khác 0 tránh lỗi tỉ lệ 0/0 trong camera controller của SceneKit trên iOS 18
        let v = SafeSCNView(frame: CGRect(x: 0, y: 0, width: 320, height: 320))
        v.backgroundColor = studioBGColor
        v.autoenablesDefaultLighting = true
        v.allowsCameraControl = true
        v.antialiasingMode = .none
        v.preferredFramesPerSecond = 30
        v.rendersContinuously = true
        v.pendingScene = scene
        v.pendingPOV = pointOfView
        v.applyPendingSceneIfReady()
        proxy?.scnView = v

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        v.addGestureRecognizer(tap)
        context.coordinator.tapRecognizer = tap
        tap.isEnabled = (onTapWorld != nil)

        for gr in v.gestureRecognizers ?? [] where gr !== tap {
            gr.isEnabled = allowCameraControl
        }
        return v
    }

    func updateUIView(_ v: SafeSCNView, context: Context) {
        context.coordinator.parent = self
        proxy?.scnView = v

        // Chỉ đổi scene khi THỰC SỰ sang scene mới -> giữ nguyên góc xoay hiện tại!
        if v.appliedScene !== scene && v.pendingScene !== scene {
            v.pendingScene = scene
            v.pendingPOV = pointOfView
        }
        v.applyPendingSceneIfReady()

        let tap = context.coordinator.tapRecognizer
        tap?.isEnabled = (onTapWorld != nil)
        for gr in v.gestureRecognizers ?? [] where gr !== tap {
            gr.isEnabled = allowCameraControl
        }
    }

    static func dismantleUIView(_ v: SafeSCNView, coordinator: Coordinator) {
        v.rendersContinuously = false
        v.isPlaying = false
        v.scene = nil
        coordinator.parent.proxy?.scnView = nil
    }

    final class Coordinator: NSObject {
        var parent: InteractiveSCNView
        weak var tapRecognizer: UITapGestureRecognizer?

        init(parent: InteractiveSCNView) {
            self.parent = parent
        }

        @objc func handleTap(_ gr: UITapGestureRecognizer) {
            guard gr.state == .ended,
                  let cb = parent.onTapWorld,
                  let v = gr.view as? SCNView else { return }
            let pt = gr.location(in: v)
            let hits = v.hitTest(pt, options: [
                .searchMode: SCNHitTestSearchMode.all.rawValue,
                .ignoreHiddenNodes: true
            ])
            guard let eye = v.pointOfView?.presentation.simdWorldPosition else { return }
            func depth(_ hit: SCNHitTestResult) -> Float {
                let p = hit.worldCoordinates
                return simd_length_squared(SIMD3<Float>(p.x, p.y, p.z) - eye)
            }
            let meshHit = hits.filter { !($0.node.geometry is SCNSphere) }
                .min { depth($0) < depth($1) }
            guard let first = meshHit else { return }
            cb(first.worldCoordinates)
        }
    }
}

// MARK: - Trim Tool (Cắt mặt bàn RANSAC + Khoanh xóa Lasso + Dọn mảnh vụn)

private enum TrimToolMode: String, CaseIterable {
    case floor = "Mặt bàn"
    case lasso = "Khoanh xóa"
    case islands = "Mảnh vụn"
    case holes = "Vá lỗ"
}

struct MeshTrimView: View {
    let record: SavedScanRecord
    let initialMesh: MeshData
    @ObservedObject var store: ScanLibraryStore
    let onDismiss: () -> Void
    let onSaved: (SavedScanRecord?) -> Void

    @State private var currentMesh: MeshData
    @State private var undoStack: [MeshData] = []
    @State private var redoStack: [MeshData] = []
    @State private var mode: TrimToolMode = .floor

    @State private var detectedPlane: DetectedPlane?
    @State private var planeOffsetMM: Float = 2.0
    @State private var invertPlane = false
    @State private var maxHoleMM: Float = 15.0
    @State private var patchStyle: PatchStyle = .curvature
    @State private var rims: [OpenRim] = []
    @State private var pickedRims = Set<Int>()
    @State private var pendingEdit: MeshData?
    @State private var smoothLevel = 2

    @State private var lassoDrawing = false
    @State private var lassoPoints: [CGPoint] = []

    @State private var scene = SCNScene()
    @State private var eye = SCNNode()
    @State private var meshNode = SCNNode()
    @State private var centerScn = SIMD3<Float>()
    @State private var scnProxy = InteractiveSCNProxy()

    @State private var isBusy = false
    @State private var statusText = ""
    @State private var showSaveChoice = false

    init(record: SavedScanRecord,
         initialMesh: MeshData,
         store: ScanLibraryStore,
         onDismiss: @escaping () -> Void,
         onSaved: @escaping (SavedScanRecord?) -> Void) {
        self.record = record
        self.initialMesh = initialMesh
        self.store = store
        self.onDismiss = onDismiss
        self.onSaved = onSaved
        _currentMesh = State(initialValue: initialMesh)
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Button("Hủy", action: onDismiss)
                Spacer()
                Text("Sửa / Cắt")
                    .font(.headline)
                Spacer()
                HStack(spacing: 12) {
                    Button {
                        performUndo()
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                    }
                    .disabled(undoStack.isEmpty || isBusy || pendingEdit != nil)
                    .accessibilityLabel("Hoàn tác")

                    Button {
                        performRedo()
                    } label: {
                        Image(systemName: "arrow.uturn.forward")
                    }
                    .disabled(redoStack.isEmpty || isBusy || pendingEdit != nil)
                    .accessibilityLabel("Làm lại")

                    Button("Lưu") {
                        showSaveChoice = true
                    }
                    .fontWeight(.semibold)
                    .disabled(isBusy || pendingEdit != nil || undoStack.isEmpty || currentMesh.indices.isEmpty)
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(Color(.secondarySystemBackground))

            ZStack {
                InteractiveSCNView(
                    scene: scene,
                    pointOfView: eye,
                    allowCameraControl: !(mode == .lasso && lassoDrawing),
                    proxy: scnProxy,
                onTapWorld: mode == .holes ? toggleRim : nil
                )

                if mode == .lasso && lassoDrawing {
                    Canvas { ctx, _ in
                        guard lassoPoints.count >= 2 else { return }
                        var path = Path()
                        path.addLines(lassoPoints)
                        if lassoPoints.count >= 3 { path.closeSubpath() }
                        ctx.fill(path, with: .color(Color.red.opacity(0.24)))
                        ctx.stroke(path, with: .color(Color.red), lineWidth: 2.2)
                    }
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 2)
                            .onChanged { val in
                                if lassoPoints.isEmpty {
                                    lassoPoints.append(val.startLocation)
                                }
                                if let last = lassoPoints.last {
                                    let d = hypot(val.location.x - last.x, val.location.y - last.y)
                                    if d >= 4.0 { lassoPoints.append(val.location) }
                                }
                            }
                            .onEnded { _ in
                                applyLassoErase()
                            }
                    )
                }

                if isBusy {
                    ProgressView()
                        .padding(18)
                        .background(Color.black.opacity(0.65))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .tint(.white)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

            Text(statusText.isEmpty
                 ? "\(currentMesh.indices.count / 3) mặt • \(currentMesh.vertices.count) đỉnh"
                 : statusText)
                .font(.caption.monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .padding(.horizontal)

            Picker("Công cụ", selection: $mode) {
                ForEach(TrimToolMode.allCases, id: \.self) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.segmented)
            .disabled(isBusy || pendingEdit != nil)
            .padding(.horizontal)

            Group {
                switch mode {
                case .floor:
                    VStack(spacing: 8) {
                        if detectedPlane != nil {
                            HStack(spacing: 8) {
                                Text("\(Int(planeOffsetMM)) mm")
                                    .font(.caption.monospacedDigit())
                                    .frame(width: 48, alignment: .leading)
                                Slider(value: $planeOffsetMM, in: -15...25, step: 0.5)
                                Toggle("Đảo", isOn: $invertPlane)
                                    .toggleStyle(.button)
                                    .font(.caption)
                            }
                            HStack(spacing: 12) {
                                Button("Tìm lại") { detectFloor() }
                                    .buttonStyle(.bordered)
                                Button("Cắt vùng đỏ", role: .destructive) { applyFloorCut() }
                                    .buttonStyle(.borderedProminent)
                                    .tint(.red)
                            }
                        } else {
                            Button("Tìm mặt bàn tự động") { detectFloor() }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.large)
                        }
                    }

                case .lasso:
                    VStack(spacing: 6) {
                        Text(lassoDrawing
                             ? "Vẽ 1 vòng ngón tay bao vùng rác để xóa ngay"
                             : "Xoay mô hình tách riêng phần rác, sau đó bật Khoanh xóa")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 12) {
                            Button(lassoDrawing ? "Chuyển sang Xoay" : "Bật Khoanh xóa") {
                                lassoPoints = []
                                lassoDrawing.toggle()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(lassoDrawing ? .orange : .blue)
                            .controlSize(.large)
                        }
                    }

                case .islands:
                    VStack(spacing: 6) {
                        Text("Tự động loại bỏ các cụm lưới vụn rời khỏi vật thể chính")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Button("Xóa mảnh rác rời") { applyRemoveIslands() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                    }

                case .holes:
                    repairPanel
                }
            }
            .padding(.horizontal)
            .disabled(isBusy)
        }
        .padding(.bottom, 8)
        .onAppear { setupScene() }
        .onChange(of: mode) { next in
            rims = []
            pickedRims.removeAll()
            pendingEdit = nil
            statusText = ""
            if next == .holes { detectRims() }
            lassoPoints = []
            lassoDrawing = false
            if next != .floor {
                refreshGeometry(cutMask: nil)
            } else if detectedPlane != nil {
                updateFloorPreview()
            }
        }
        .onChange(of: planeOffsetMM) { _ in
            if mode == .floor && detectedPlane != nil { updateFloorPreview() }
        }
        .onChange(of: invertPlane) { _ in
            if mode == .floor && detectedPlane != nil { updateFloorPreview() }
        }
        .confirmationDialog("Lưu thay đổi cắt lưới?", isPresented: $showSaveChoice, titleVisibility: .visible) {
            if initialMesh.primitives.isEmpty {
                Button("Lưu đè file gốc") { saveOverwrite() }
            }
            Button("Lưu thành bản mới") { saveAsCopy() }
            Button("Hủy", role: .cancel) {}
        }
    }

    private func setupScene() {
        let built = makeStudioScene()
        let newScene = built.0
        let newEye = built.1
        let node = SCNNode()
        newScene.rootNode.addChildNode(node)

        let bounds = computeBoundsCenterAndEyeZ(currentMesh.vertices)
        centerScn = bounds.centerScn
        newEye.position = SCNVector3(0, 0, bounds.eyeZ)

        scene = newScene
        eye = newEye
        meshNode = node
        refreshGeometry(cutMask: nil)
    }

    private func refreshGeometry(cutMask: [Bool]?) {
        let geo: SCNGeometry?
        if let cutMask {
            geo = MeshTrimEngine.makeCutPreviewGeometry(mesh: currentMesh, cutVertexMask: cutMask, flip: meshFlip, offset: -centerScn)
        } else {
            geo = MeshTrimEngine.makeColoredGeometry(
                mesh: currentMesh,
                color: UIColor(red: 0.22, green: 0.78, blue: 0.45, alpha: 1.0),
                flip: meshFlip,
                offset: -centerScn
            )
        }
        SCNTransaction.begin()
        SCNTransaction.animationDuration = 0
        meshNode.geometry = geo
        SCNTransaction.commit()
    }

    private func pushUndo(_ snapshot: MeshData) {
        undoStack.append(snapshot)
        if undoStack.count > 10 { undoStack.removeFirst() }
        redoStack.removeAll()
    }

    private func performUndo() {
        guard let prev = undoStack.popLast() else { return }
        redoStack.append(currentMesh)
        if redoStack.count > 10 { redoStack.removeFirst() }
        currentMesh = prev
        if mode == .holes { detectRims() }
        detectedPlane = nil
        refreshGeometry(cutMask: nil)
        statusText = "Đã hoàn tác • \(currentMesh.indices.count / 3) mặt"
    }

    private func performRedo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(currentMesh)
        if undoStack.count > 10 { undoStack.removeFirst() }
        currentMesh = next
        if mode == .holes { detectRims() }
        detectedPlane = nil
        refreshGeometry(cutMask: nil)
        statusText = "Đã làm lại • \(currentMesh.indices.count / 3) mặt"
    }

    private func detectFloor() {
        let meshCopy = currentMesh
        isBusy = true
        statusText = "Đang tìm mặt phẳng lớn nhất..."
        DispatchQueue.global(qos: .userInitiated).async {
            let plane = MeshTrimEngine.detectDominantPlane(in: meshCopy)
            DispatchQueue.main.async {
                isBusy = false
                if let plane {
                    detectedPlane = plane
                    planeOffsetMM = 2.0
                    invertPlane = false
                    updateFloorPreview()
                    statusText = String(format: "Đã tìm thấy mặt bàn (%.0f%% điểm) • Kéo thanh chỉnh cao độ", plane.inlierRatio * 100)
                } else {
                    statusText = "Không thấy mặt phẳng rõ ràng"
                }
            }
        }
    }

    private func updateFloorPreview() {
        guard let plane = detectedPlane else { return }
        let mask = MeshTrimEngine.planeCutVertexMask(
            mesh: currentMesh,
            plane: plane,
            offsetMeters: planeOffsetMM / 1000.0,
            invert: invertPlane
        )
        refreshGeometry(cutMask: mask)
    }

    private func applyFloorCut() {
        guard let plane = detectedPlane else { return }
        let before = currentMesh
        let offsetM = planeOffsetMM / 1000.0
        let inv = invertPlane
        isBusy = true
        statusText = "Đang cắt mặt bàn..."
        DispatchQueue.global(qos: .userInitiated).async {
            let cutMask = MeshTrimEngine.planeCutVertexMask(mesh: before, plane: plane, offsetMeters: offsetM, invert: inv)
            let keepMask = cutMask.map { !$0 }
            let trimmed = MeshTrimEngine.applyVertexKeepMask(mesh: before, keepVertex: keepMask, removeIslands: true)
            DispatchQueue.main.async {
                isBusy = false
                guard !trimmed.indices.isEmpty else {
                    statusText = "Không thể cắt hết toàn bộ vật thể"
                    return
                }
                pushUndo(before)
                currentMesh = trimmed
                detectedPlane = nil
                refreshGeometry(cutMask: nil)
                statusText = "Đã cắt xong • Còn \(currentMesh.indices.count / 3) mặt"
            }
        }
    }

    private func applyLassoErase() {
        let poly = lassoPoints
        lassoPoints = []
        guard poly.count >= 3 else { return }

        let triCount = currentMesh.indices.count / 3
        guard triCount > 0 else { return }

        // Chiếu tâm từng tam giác sang tọa độ 2D trên main thread (SceneKit projectPoint)
        var keepTri = [Bool](repeating: true, count: triCount)
        var removed = 0
        for t in 0..<triCount {
            let k = t * 3
            let v0 = currentMesh.vertices[Int(currentMesh.indices[k])]
            let v1 = currentMesh.vertices[Int(currentMesh.indices[k + 1])]
            let v2 = currentMesh.vertices[Int(currentMesh.indices[k + 2])]
            let cScn = meshFlip((v0 + v1 + v2) / 3.0) - centerScn
            if let pt2D = scnProxy.projectPoint(cScn), MeshTrimEngine.pointInPolygon2D(pt2D, polygon: poly) {
                keepTri[t] = false
                removed += 1
            }
        }

        guard removed > 0 else {
            statusText = "Không có tam giác nào trong vùng khoanh"
            return
        }
        guard removed < triCount else {
            statusText = "Không thể xóa toàn bộ mô hình"
            return
        }

        let before = currentMesh
        isBusy = true
        DispatchQueue.global(qos: .userInitiated).async {
            let cleaned = MeshTrimEngine.applyTriangleKeepMask(mesh: before, keepTriangle: keepTri, removeIslands: true)
            DispatchQueue.main.async {
                isBusy = false
                guard !cleaned.indices.isEmpty else {
                    statusText = "Không thể xóa toàn bộ mô hình"
                    return
                }
                pushUndo(before)
                currentMesh = cleaned
                refreshGeometry(cutMask: nil)
                statusText = "Đã xóa \(removed) mặt • Còn \(currentMesh.indices.count / 3) mặt"
            }
        }
    }

    private func applyRemoveIslands() {
        let before = currentMesh
        let oldTris = before.indices.count / 3
        isBusy = true
        statusText = "Đang dọn mảnh vụn..."
        DispatchQueue.global(qos: .userInitiated).async {
            let cleaned = TSDFMesher.removeSmallIslands(before)
            DispatchQueue.main.async {
                isBusy = false
                let diff = oldTris - (cleaned.indices.count / 3)
                guard diff > 0 else {
                    statusText = "Không còn mảnh rác rời nào"
                    return
                }
                pushUndo(before)
                currentMesh = cleaned
                refreshGeometry(cutMask: nil)
                statusText = "Đã dọn \(diff) mặt rác • Còn \(cleaned.indices.count / 3) mặt"
            }
        }
    }

    private var repairPanel: some View {
        VStack(spacing: 6) {
            if let edit = pendingEdit {
                Text(edit.vertices.count == currentMesh.vertices.count ? "Đang xem thử làm mịn" : "Đang xem thử • vùng vá màu cam").font(.caption)
                HStack {
                    Button("Bỏ thay đổi") {
                        pendingEdit = nil
                        paintRims()
                        statusText = "Đã bỏ bản xem thử"
                    }.buttonStyle(.bordered)
                    Button("Áp dụng") {
                        pushUndo(currentMesh)
                        currentMesh = edit
                        detectedPlane = nil
                        pendingEdit = nil
                        refreshGeometry(cutMask: nil)
                        detectRims()
                    }.buttonStyle(.borderedProminent)
                }
            } else {
                Text("Chạm mép để đổi • Cam sẽ vá \(pickedRims.count)/\(rims.count) • Xanh dương giữ lại")
                    .font(.caption2).minimumScaleFactor(0.72).lineLimit(1)
                Picker("Kiểu vá", selection: $patchStyle) {
                    ForEach(PatchStyle.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
                HStack {
                    Text("Chu vi ≤ \(Int(maxHoleMM)) mm").font(.caption.monospacedDigit())
                    Slider(value: $maxHoleMM, in: 3...120, step: 1, onEditingChanged: { editing in
                        guard !editing else { return }
                        pickedRims = Set(pickedRims.filter { rims.indices.contains($0) && rims[$0].perimeterMM <= maxHoleMM })
                        paintRims()
                    })
                    Button("Chọn tự động") { autoPick() }.font(.caption)
                }
                HStack {
                    Button("Bỏ chọn") { pickedRims.removeAll(); paintRims() }.font(.caption)
                    Button("Xem trước vá") { previewRepair(smooth: false) }
                        .buttonStyle(.borderedProminent).disabled(pickedRims.isEmpty)
                }
                HStack {
                    Picker("Mức mịn", selection: $smoothLevel) {
                        Text("Nhẹ").tag(1)
                        Text("Vừa").tag(2)
                        Text("Mạnh").tag(4)
                    }.pickerStyle(.segmented)
                    Button("Thử làm mịn") { previewRepair(smooth: true) }
                        .buttonStyle(.bordered).font(.caption)
                }
            }
        }
    }

    private func detectRims() {
        rims = []
        pickedRims.removeAll()
        isBusy = true
        let mesh = currentMesh
        DispatchQueue.global(qos: .userInitiated).async {
            let found = MeshRepair.rims(mesh)
            DispatchQueue.main.async {
                rims = found
                isBusy = false
                autoPick()
            }
        }
    }

    private func autoPick() {
        pickedRims = Set(rims.indices.filter { rims[$0].perimeterMM <= maxHoleMM && !rims[$0].protect })
        paintRims()
        statusText = rims.isEmpty ? "Không thấy vòng biên hở" : "Tự chọn bỏ qua biên gần tròn • kiểm tra trước khi vá"
    }

    private func toggleRim(_ hit: SCNVector3) {
        guard !isBusy, pendingEdit == nil else { return }
        let p = meshFlip(SIMD3<Float>(hit.x,hit.y,hit.z) + centerScn)
        var best = -1, distance: Float = 0.006
        for i in rims.indices {
            for j in rims[i].ids {
                let d = simd_distance(currentMesh.vertices[j],p)
                if d < distance { best = i; distance = d }
            }
        }
        guard best >= 0 else { statusText = "Chạm sát mép đã tô màu"; return }
        guard rims[best].canFill else { statusText = "Biên phức tạp • cần quét bù"; return }
        if pickedRims.remove(best) == nil { pickedRims.insert(best) }
        let label = pickedRims.contains(best) ? "Sẽ vá" : "Giữ lại"
        statusText = String(format: "%@ • chu vi %.1f mm", label, rims[best].perimeterMM)
        paintRims()
    }

    private func paintRims() {
        var colors = [SIMD4<Float>](repeating: SIMD4(0.36,0.68,0.58,1), count: currentMesh.vertices.count)
        for i in rims.indices {
            let color: SIMD4<Float> = pickedRims.contains(i) ? SIMD4(1,0.32,0.04,1) : SIMD4(0.07,0.42,1,1)
            for j in rims[i].ids { colors[j] = color }
        }
        meshNode.geometry = MeshTrimEngine.makeColoredGeometry(mesh: currentMesh, color: .white,
                                                              colors: colors, flip: meshFlip, offset: -centerScn)
    }

    private func previewRepair(smooth: Bool) {
        let mesh = currentMesh, loops = rims, selection = pickedRims, style = patchStyle
        let level = smoothLevel
        isBusy = true
        DispatchQueue.global(qos: .userInitiated).async {
            let edit = smooth ? MeshRepair.smooth(mesh, iterations: level)
                : MeshRepair.fill(mesh, rims: loops, selected: selection, style: style)
            var colors = [SIMD4<Float>](repeating: SIMD4(0.25,0.76,0.52,1), count: edit.vertices.count)
            for i in mesh.vertices.count..<edit.vertices.count { colors[i] = SIMD4(1,0.38,0.06,1) }
            DispatchQueue.main.async {
                pendingEdit = edit
                meshNode.geometry = MeshTrimEngine.makeColoredGeometry(mesh: edit, color: .white,
                                                                      colors: colors, flip: meshFlip, offset: -centerScn)
                statusText = smooth ? "Làm mịn giữ biên • \(level) lượt" : "Vá thử \(selection.count) vùng • \(style.rawValue)"
                isBusy = false
            }
        }
    }

    private func saveOverwrite() {
        isBusy = true
        store.updateScan(id: record.id, mesh: currentMesh) { updated in
            isBusy = false
            guard let updated else { statusText = "Lưu thất bại"; return }
            onSaved(updated)
        }
    }

    private func saveAsCopy() {
        isBusy = true
        var copy = currentMesh
        copy.primitives = []
        store.saveScan(mesh: copy, modeSummary: record.modeSummary, customName: "\(record.name) (Cắt)") { created in
            isBusy = false
            guard let created else { statusText = "Lưu thất bại"; return }
            onSaved(created)
        }
    }
}

// MARK: - Semi-Auto 2-4 Scan Merge (3-Point Picking -> Auto ICP -> TSDF Re-Fusion)

private enum MergePickTab {
    case base
    case src
}

private enum MergeStep {
    case select
    case pick
    case preview
    case fusing
}

private enum MergeResolution: String, CaseIterable {
    case detail = "0.8 mm"
    case fine = "Mịn 1.0mm"
    case medium = "Vừa 1.35mm"
    case coarse = "Lớn 1.8mm"

    var voxelSize: Float {
        switch self {
        case .detail: return 0.0008
        case .fine: return 0.0010
        case .medium: return 0.00135
        case .coarse: return 0.0018
        }
    }
}

struct MeshMergeView: View {
    @ObservedObject var store: ScanLibraryStore
    let onClose: () -> Void
    let onMergedSaved: (SavedScanRecord) -> Void

    private static let pickColors: [UIColor] = [.systemRed, .systemYellow, .systemPurple, .systemOrange]
    private static let pickColorNames = ["Đỏ", "Vàng", "Tím", "Cam"]
    private static let slotLabels = ["Gốc A", "Ghép B", "Ghép C", "Ghép D"]

    @State private var step: MergeStep = .select
    @State private var selectedIDs: [String] = []

    @State private var alignedItems: [(record: SavedScanRecord, mesh: MeshData, transform: simd_float4x4)] = []
    @State private var queueIndex = 1
    @State private var queueRecords: [SavedScanRecord] = []
    @State private var currentSrcMesh: MeshData?
    @State private var candidateResult: AlignmentResult?
    @State private var twoHalves = false
    @State private var beforeFine: AlignmentResult?

    @State private var activeTab: MergePickTab = .base
    @State private var pickMode = false
    @State private var showOther = true
    @State private var pickedBasePts: [SIMD3<Float>] = []
    @State private var pickedSrcPts: [SIMD3<Float>] = []
    @State private var pickProxy = InteractiveSCNProxy()
    @State private var previewProxy = InteractiveSCNProxy()

    @State private var baseScene = SCNScene()
    @State private var baseEye = SCNNode()
    @State private var baseRootNode = SCNNode()
    @State private var baseMarkersNode = SCNNode()
    @State private var baseCenterScn = SIMD3<Float>()
    @State private var baseDefaultEyeZ: Float = 0.35
    @State private var baseTriCount: Int = 0

    @State private var srcScene = SCNScene()
    @State private var srcEye = SCNNode()
    @State private var srcMeshNode = SCNNode()
    @State private var srcMarkersNode = SCNNode()
    @State private var srcCenterScn = SIMD3<Float>()
    @State private var srcDefaultEyeZ: Float = 0.35
    @State private var srcTriCount: Int = 0

    @State private var previewScene = SCNScene()
    @State private var previewEye = SCNNode()
    @State private var previewDefaultEyeZ: Float = 0.35

    @State private var resolution: MergeResolution = .fine
    @State private var isBusy = false
    @State private var statusText = ""

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Button(step == .select ? "Đóng" : "Hủy", action: onClose)
                    .disabled(isBusy || step == .fusing)
                Spacer()
                Text(headerTitle)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                Color.clear.frame(width: 44, height: 1)
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(Color(.secondarySystemBackground))

            switch step {
            case .select:
                selectView
            case .pick:
                pickView.disabled(isBusy)
            case .preview:
                previewView
            case .fusing:
                fusingView
            }
        }
        .padding(.bottom, 8)
    }

    private var headerTitle: String {
        switch step {
        case .select: return "Chọn 2–4 bản quét để ghép"
        case .pick: return "Chấm điểm (\(queueIndex)/\(max(1, queueRecords.count - 1)))"
        case .preview: return "Kiểm tra khớp"
        case .fusing: return "Đang hòa lưới TSDF"
        }
    }

    private var selectView: some View {
        VStack(spacing: 10) {
            Text("Chạm theo thứ tự: mẫu đầu là Gốc A (xanh lá), các mẫu tiếp theo (tối đa 3) sẽ ghép lần lượt vào A.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)

            List(store.records) { rec in
                let idx = selectedIDs.firstIndex(of: rec.id)
                Button {
                    toggleSelect(rec.id)
                } label: {
                    HStack(spacing: 12) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 8)
                                .fill(idx == 0 ? Color.green : (idx != nil ? Color.blue : Color(.tertiarySystemFill)))
                                .frame(width: 58, height: 32)
                            Text(idx.map { Self.slotLabels[$0] } ?? "Chọn")
                                .font(.caption2.bold())
                                .foregroundStyle(idx != nil ? .white : .secondary)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(rec.name)
                                .font(.body.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text("\(rec.triangleCount) mặt • \(rec.modeSummary)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                }
            }
            .listStyle(.plain)

            Button {
                startMergeSession()
            } label: {
                if isBusy {
                    HStack(spacing: 8) {
                        ProgressView().tint(.white)
                        Text("Đang tải...")
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    Text("Bắt đầu ghép (\(selectedIDs.count) mẫu)")
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(selectedIDs.count < 2 || isBusy)
            .padding(.horizontal)
        }
    }

    private var companionPreview: some View {
        VStack(alignment: .leading, spacing: 3) {
            if showOther {
                InteractiveSCNView(scene: activeTab == .base ? srcScene : baseScene,
                                   pointOfView: activeTab == .base ? srcEye : baseEye,
                                   allowCameraControl: false)
                    .allowsHitTesting(false)
                    .frame(width: 105, height: 110)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.7)))
                    .contentShape(Rectangle())
                    .onTapGesture { if !isBusy { switchPickTab(to: activeTab == .base ? .src : .base) } }
            }
            Button {
                showOther.toggle()
            } label: {
                Label(showOther ? (activeTab == .base ? "Ẩn B" : "Ẩn A") : "So A/B",
                      systemImage: showOther ? "eye.slash" : "rectangle.on.rectangle")
                    .font(.caption2.bold())
                    .padding(6)
                    .background(Color.black.opacity(0.65))
                    .foregroundStyle(.white)
                    .clipShape(Capsule())
            }
        }
        .padding(8)
    }

    private var pickView: some View {
        let srcName = queueIndex < queueRecords.count ? queueRecords[queueIndex].name : "Mẫu B"
        let activeScene = (activeTab == .base) ? baseScene : srcScene
        let activeEye = (activeTab == .base) ? baseEye : srcEye
        let activePtsCount = (activeTab == .base) ? pickedBasePts.count : pickedSrcPts.count
        let activeAccent: Color = (activeTab == .base) ? .green : .blue

        return VStack(spacing: 6) {
            if queueIndex == 1 {
                Picker("Kiểu ghép", selection: $twoHalves) {
                    Text("Thông thường").tag(false)
                    Text("Hai nửa trụ").tag(true)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .disabled(isBusy)
                .onChange(of: twoHalves) { _ in statusText = "" }
            }
            HStack(spacing: 8) {
                Button {
                    switchPickTab(to: .base)
                } label: {
                    VStack(spacing: 2) {
                        Text("Gốc A • \(pickedBasePts.count) điểm")
                            .font(.caption.bold())
                            .lineLimit(1)
                        Text("\(baseTriCount) mặt")
                            .font(.caption2.monospacedDigit())
                            .opacity(0.85)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(activeTab == .base ? Color.green.opacity(0.85) : Color(.tertiarySystemFill))
                    .foregroundStyle(activeTab == .base ? .white : .primary)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                Button {
                    switchPickTab(to: .src)
                } label: {
                    VStack(spacing: 2) {
                        Text("\(srcName) • \(pickedSrcPts.count) điểm")
                            .font(.caption.bold())
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                        Text("\(srcTriCount) mặt")
                            .font(.caption2.monospacedDigit())
                            .opacity(0.85)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(activeTab == .src ? Color.blue.opacity(0.85) : Color(.tertiarySystemFill))
                    .foregroundStyle(activeTab == .src ? .white : .primary)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
            .padding(.horizontal, 8)

            ZStack(alignment: .topTrailing) {
                InteractiveSCNView(
                    scene: activeScene,
                    pointOfView: activeEye,
                    allowCameraControl: !pickMode,
                    proxy: pickProxy,
                    onTapWorld: pickMode ? { worldPt in
                        if activeTab == .base {
                            handlePickBase(worldPt)
                        } else {
                            handlePickSrc(worldPt)
                        }
                    } : nil
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(activeAccent.opacity(pickMode ? 0.9 : 0.35), lineWidth: 1.5))
                    .overlay(alignment: .bottomLeading) { companionPreview }

                HStack(spacing: 6) {
                    Button {
                        if activeTab == .base {
                            baseEye.simdTransform = matrix_identity_float4x4
                            baseEye.position = SCNVector3(0, 0, baseDefaultEyeZ)
                            pickProxy.resetCamera(to: baseEye)
                        } else {
                            srcEye.simdTransform = matrix_identity_float4x4
                            srcEye.position = SCNVector3(0, 0, srcDefaultEyeZ)
                            pickProxy.resetCamera(to: srcEye)
                        }
                    } label: {
                        Label("Đặt lại góc", systemImage: "arrow.counterclockwise")
                            .font(.caption2.bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color.black.opacity(0.62))
                            .foregroundStyle(.white)
                            .clipShape(Capsule())
                    }

                    Button {
                        undoLastActiveTabPoint()
                    } label: {
                        Label("Lùi 1 điểm", systemImage: "arrow.uturn.backward")
                            .font(.caption2.bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color.black.opacity(activePtsCount > 0 ? 0.62 : 0.32))
                            .foregroundStyle(activePtsCount > 0 ? .white : .gray)
                            .clipShape(Capsule())
                    }
                    .disabled(activePtsCount == 0)

                    Button {
                        clearActiveTabPoints()
                    } label: {
                        Label("Xóa điểm", systemImage: "trash")
                            .font(.caption2.bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color.black.opacity(activePtsCount > 0 ? 0.62 : 0.32))
                            .foregroundStyle(activePtsCount > 0 ? .white : .gray)
                            .clipShape(Capsule())
                    }
                    .disabled(activePtsCount == 0)
                }
                .padding(8)
            }
            .padding(.horizontal, 6)

            Text(statusText.isEmpty
                ? (twoHalves ? "Chấm cùng thứ tự trên A và B. Chọn 2 điểm ở đầu lệch và 1–2 điểm xa trên mép chung."
                    : "Thử tự động hoặc chọn 3–4 cặp cùng thứ tự trên cả hai bản quét.")
                : statusText)
                .font(.caption.monospacedDigit())
                .lineLimit(2)
                .minimumScaleFactor(0.72)
                .padding(.horizontal)

            HStack(spacing: 8) {
                Button {
                    if pickedBasePts.isEmpty && pickedSrcPts.isEmpty {
                        runAutoAlign()
                    } else {
                        runAlignmentICP()
                    }
                } label: {
                    if isBusy && pickedBasePts.isEmpty {
                        ProgressView().padding(.horizontal, 6)
                    } else {
                        Label(pickedBasePts.isEmpty && pickedSrcPts.isEmpty ? "Tự động ghép" : "Ghép có neo", systemImage: "wand.and.stars")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.purple)
                .disabled(isBusy || pickedBasePts.count != pickedSrcPts.count || (1...2).contains(pickedBasePts.count))

                Button(pickMode ? "Xoay" : "Chấm điểm") {
                    pickMode.toggle()
                }
                .buttonStyle(.borderedProminent)
                .tint(pickMode ? .orange : .blue)
                .disabled(isBusy)

                Button {
                    runAlignmentICP(exact: true)
                } label: {
                    if isBusy && !pickedBasePts.isEmpty {
                        ProgressView().padding(.horizontal, 6)
                    } else {
                        Text("Chỉ dùng điểm")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .disabled(isBusy || pickedBasePts.count < 3 || pickedBasePts.count != pickedSrcPts.count)
            }
            .font(.caption.bold())
            .padding(.horizontal)
        }
    }

    private var previewView: some View {
        VStack(spacing: 8) {
            ZStack(alignment: .topTrailing) {
                InteractiveSCNView(
                    scene: previewScene,
                    pointOfView: previewEye,
                    allowCameraControl: true,
                    proxy: previewProxy
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()

                Button {
                    previewEye.simdTransform = matrix_identity_float4x4
                    previewEye.position = SCNVector3(0, 0, previewDefaultEyeZ)
                    previewProxy.resetCamera(to: previewEye)
                } label: {
                    Label("Đặt lại góc", systemImage: "arrow.counterclockwise")
                        .font(.caption2.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.black.opacity(0.62))
                        .foregroundStyle(.white)
                        .clipShape(Capsule())
                }
                .padding(8)
            }

            if let res = candidateResult {
                Text(String(format: "RMS bề mặt %.2f mm • Vùng trùng ước tính %.0f%%", res.rmsMM, res.inlierRatio * 100))
                    .font(.caption.bold().monospacedDigit())
                    .foregroundStyle(res.rmsMM < 1.2 ? .green : .orange)
                if let error = res.anchorErrorMM {
                    Text(String(format: "RMS điểm chấm %.2f mm", error)).font(.caption.monospacedDigit())
                }
                if res.guide?.halves == true {
                    Text("Kiểm tra đầu lệch và cả hai đường nối trước khi lưu.")
                        .font(.caption).foregroundStyle(.orange)
                }
                if let previous = beforeFine {
                    Button("Hoàn tác khớp tinh") { restoreAlignment(previous) }
                        .font(.caption).disabled(isBusy)
                }
            }

            Text("Cách đỉnh gần nhất • 🟢 ≤1  🟡 ≤2  🔴 <5  🔵 ≥5 mm")
                .font(.caption2).minimumScaleFactor(0.7).lineLimit(1)
            if !statusText.isEmpty { Text(statusText).font(.caption2) }
            let isLast = (queueIndex + 1 >= queueRecords.count)
            if isLast {
                Picker("Độ mịn hòa lưới", selection: $resolution) {
                    ForEach(MergeResolution.allCases, id: \.self) { r in
                        Text(r.rawValue).tag(r)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
            }

            HStack(spacing: 10) {
                Button("Sửa điểm") {
                    candidateResult = nil
                    beforeFine = nil
                    statusText = ""
                    step = .pick
                }
                .buttonStyle(.bordered)
                .disabled(isBusy)

                Button {
                    runRefineFineOnly()
                } label: {
                    if isBusy {
                        ProgressView().padding(.horizontal, 6)
                    } else {
                        Text("Khớp tinh thêm")
                    }
                }
                .buttonStyle(.bordered)
                .tint(.cyan)
                .disabled(isBusy || candidateResult == nil)

                Button(isLast ? "Hòa lưới & Lưu" : "Ghép mẫu tiếp") {
                    confirmCurrentAlignment()
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .disabled(isBusy)
            }
            .font(.caption.bold())
            .padding(.horizontal)
        }
    }

    private var fusingView: some View {
        VStack(spacing: 16) {
            Spacer()
            ProgressView()
                .scaleEffect(1.5)
            Text("Đang hòa lưới Sparse TSDF (\(alignedItems.count) bản quét)...")
                .font(.headline)
            Text(statusText)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
    }

    private func toggleSelect(_ id: String) {
        if let i = selectedIDs.firstIndex(of: id) {
            selectedIDs.remove(at: i)
        } else if selectedIDs.count < 4 {
            selectedIDs.append(id)
        }
    }

    private func startMergeSession() {
        let recs = selectedIDs.compactMap { id in store.records.first(where: { $0.id == id }) }
        guard recs.count >= 2 else { return }
        queueRecords = recs
        alignedItems = []
        queueIndex = 1
        isBusy = true
        statusText = "Đang tải mẫu gốc..."

        store.loadMesh(for: recs[0]) { baseMesh in
            guard let baseMesh, !baseMesh.vertices.isEmpty else {
                isBusy = false
                statusText = "Lỗi đọc mẫu gốc"
                return
            }
            alignedItems = [(recs[0], baseMesh, matrix_identity_float4x4)]
            loadNextSourceAndEnterPick()
        }
    }

    private func loadNextSourceAndEnterPick() {
        guard queueIndex < queueRecords.count else {
            runFinalFusion()
            return
        }
        let rec = queueRecords[queueIndex]
        isBusy = true
        store.loadMesh(for: rec) { mesh in
            isBusy = false
            guard let mesh, !mesh.vertices.isEmpty else {
                statusText = "Lỗi đọc \(rec.name)"
                return
            }
            currentSrcMesh = mesh
            beforeFine = nil
            if queueIndex != 1 { twoHalves = false }
            pickedBasePts = []
            pickedSrcPts = []
            pickMode = false
            candidateResult = nil
            statusText = ""
            setupPickScenes()
            step = .pick
        }
    }

    private func switchPickTab(to next: MergePickTab) {
        guard next != activeTab else { return }
        if let tf = pickProxy.currentCameraTransform() {
            if activeTab == .base {
                baseEye.simdTransform = tf
            } else {
                srcEye.simdTransform = tf
            }
        }
        activeTab = next
    }

    private func undoLastActiveTabPoint() {
        if activeTab == .base {
            guard !pickedBasePts.isEmpty else { return }
            pickedBasePts.removeLast()
            rebuildMarkerSpheres(node: baseMarkersNode, pts: pickedBasePts, center: baseCenterScn, radius: markerRadius(for: baseCenterScn, eyeZ: baseDefaultEyeZ))
            statusText = "Đã lùi 1 điểm trên Gốc A (còn \(pickedBasePts.count))"
        } else {
            guard !pickedSrcPts.isEmpty else { return }
            pickedSrcPts.removeLast()
            rebuildMarkerSpheres(node: srcMarkersNode, pts: pickedSrcPts, center: srcCenterScn, radius: markerRadius(for: srcCenterScn, eyeZ: srcDefaultEyeZ))
            statusText = "Đã lùi 1 điểm trên Mẫu B (còn \(pickedSrcPts.count))"
        }
    }

    private func clearActiveTabPoints() {
        if activeTab == .base {
            pickedBasePts.removeAll()
            rebuildMarkerSpheres(node: baseMarkersNode, pts: pickedBasePts, center: baseCenterScn, radius: markerRadius(for: baseCenterScn, eyeZ: baseDefaultEyeZ))
            statusText = "Đã xóa các điểm trên Gốc A"
        } else {
            pickedSrcPts.removeAll()
            rebuildMarkerSpheres(node: srcMarkersNode, pts: pickedSrcPts, center: srcCenterScn, radius: markerRadius(for: srcCenterScn, eyeZ: srcDefaultEyeZ))
            statusText = "Đã xóa các điểm trên Mẫu B"
        }
    }

    private func setupPickScenes() {
        // Build accumulated base scene in A's coordinate frame
        var allBasePts: [SIMD3<Float>] = []
        var totalBaseTris = 0
        for item in alignedItems {
            totalBaseTris += item.mesh.indices.count / 3
            let strideStep = max(1, item.mesh.vertices.count / 4000)
            for i in stride(from: 0, to: item.mesh.vertices.count, by: strideStep) {
                let p4 = item.transform * SIMD4<Float>(item.mesh.vertices[i], 1)
                allBasePts.append(SIMD3<Float>(p4.x, p4.y, p4.z))
            }
        }
        let bBounds = computeBoundsCenterAndEyeZ(allBasePts)
        baseCenterScn = bBounds.centerScn
        baseDefaultEyeZ = bBounds.eyeZ
        baseTriCount = totalBaseTris

        let bScenePair = makeStudioScene(eyePosition: SCNVector3(0, 0, bBounds.eyeZ))
        let bRoot = SCNNode()
        let bMarkers = SCNNode()
        bScenePair.0.rootNode.addChildNode(bRoot)
        bScenePair.0.rootNode.addChildNode(bMarkers)

        for item in alignedItems {
            let xfMesh = applyTransform(item.mesh, transform: item.transform)
            if let geo = MeshTrimEngine.makeColoredGeometry(
                mesh: xfMesh,
                color: UIColor(red: 0.22, green: 0.78, blue: 0.45, alpha: 1.0),
                flip: meshFlip,
                offset: -bBounds.centerScn
            ) {
                bRoot.addChildNode(SCNNode(geometry: geo))
            }
        }
        baseScene = bScenePair.0
        baseEye = bScenePair.1
        baseRootNode = bRoot
        baseMarkersNode = bMarkers

        // Build current source scene
        guard let srcMesh = currentSrcMesh else { return }
        let sBounds = computeBoundsCenterAndEyeZ(srcMesh.vertices)
        srcCenterScn = sBounds.centerScn
        srcDefaultEyeZ = sBounds.eyeZ
        srcTriCount = srcMesh.indices.count / 3

        let sScenePair = makeStudioScene(eyePosition: SCNVector3(0, 0, sBounds.eyeZ))
        let sNode = SCNNode()
        let sMarkers = SCNNode()
        sNode.geometry = MeshTrimEngine.makeColoredGeometry(
            mesh: srcMesh,
            color: UIColor(red: 0.22, green: 0.56, blue: 0.96, alpha: 1.0),
            flip: meshFlip,
            offset: -sBounds.centerScn
        )
        sScenePair.0.rootNode.addChildNode(sNode)
        sScenePair.0.rootNode.addChildNode(sMarkers)

        srcScene = sScenePair.0
        srcEye = sScenePair.1
        srcMeshNode = sNode
        srcMarkersNode = sMarkers
        activeTab = .base
    }

    private func markerRadius(for center: SIMD3<Float>, eyeZ: Float) -> CGFloat {
        CGFloat(max(0.0022, min(0.012, eyeZ * 0.012)))
    }

    private func handlePickBase(_ worldPt: SCNVector3) {
        guard !isBusy, pickedBasePts.count < 4 else { return }
        let orig = meshFlip(SIMD3<Float>(worldPt.x, worldPt.y, worldPt.z) + baseCenterScn)
        pickedBasePts.append(orig)
        rebuildMarkerSpheres(node: baseMarkersNode, pts: pickedBasePts, center: baseCenterScn, radius: markerRadius(for: baseCenterScn, eyeZ: baseDefaultEyeZ))
        let colorName = Self.pickColorNames[pickedBasePts.count - 1]
        statusText = "Đã chấm Gốc A #\(pickedBasePts.count) (\(colorName))"
    }

    private func handlePickSrc(_ worldPt: SCNVector3) {
        guard !isBusy, pickedSrcPts.count < 4 else { return }
        let orig = meshFlip(SIMD3<Float>(worldPt.x, worldPt.y, worldPt.z) + srcCenterScn)
        pickedSrcPts.append(orig)
        rebuildMarkerSpheres(node: srcMarkersNode, pts: pickedSrcPts, center: srcCenterScn, radius: markerRadius(for: srcCenterScn, eyeZ: srcDefaultEyeZ))
        let colorName = Self.pickColorNames[pickedSrcPts.count - 1]
        statusText = "Đã chấm Mẫu B #\(pickedSrcPts.count) (\(colorName))"
    }

    private func rebuildMarkerSpheres(node: SCNNode, pts: [SIMD3<Float>], center: SIMD3<Float>, radius: CGFloat) {
        for c in node.childNodes { c.removeFromParentNode() }
        for (i, p) in pts.enumerated() {
            let sp = meshFlip(p) - center
            let color = Self.pickColors[i % Self.pickColors.count]
            node.addChildNode(makeSphereMarkerNode(atScnPos: SCNVector3(sp.x, sp.y, sp.z), color: color, radius: radius))
        }
    }

    private func applyTransform(_ mesh: MeshData, transform xf: simd_float4x4) -> MeshData {
        var outV: [SIMD3<Float>] = []
        outV.reserveCapacity(mesh.vertices.count)
        var outN: [SIMD3<Float>] = []
        outN.reserveCapacity(mesh.normals.count)
        for i in 0..<mesh.vertices.count {
            let p4 = xf * SIMD4<Float>(mesh.vertices[i], 1)
            outV.append(SIMD3<Float>(p4.x, p4.y, p4.z))
            let rawN = i < mesh.normals.count ? mesh.normals[i] : SIMD3<Float>(0, 0, 1)
            let n4 = xf * SIMD4<Float>(rawN, 0)
            outN.append(SIMD3<Float>(n4.x, n4.y, n4.z))
        }
        return MeshData(vertices: outV, normals: outN, indices: mesh.indices)
    }

    private func buildCombinedTargetMesh() -> MeshData {
        var outV: [SIMD3<Float>] = []
        var outN: [SIMD3<Float>] = []
        var outI: [Int32] = []
        for item in alignedItems {
            let baseOffset = Int32(outV.count)
            let xf = item.transform
            for i in 0..<item.mesh.vertices.count {
                let p4 = xf * SIMD4<Float>(item.mesh.vertices[i], 1)
                outV.append(SIMD3<Float>(p4.x, p4.y, p4.z))
                let rawN = i < item.mesh.normals.count ? item.mesh.normals[i] : SIMD3<Float>(0, 0, 1)
                let n4 = xf * SIMD4<Float>(rawN, 0)
                outN.append(SIMD3<Float>(n4.x, n4.y, n4.z))
            }
            for idx in item.mesh.indices {
                outI.append(idx + baseOffset)
            }
        }
        return MeshData(vertices: outV, normals: outN, indices: outI)
    }

    private func runAutoAlign() {
        guard let srcMesh = currentSrcMesh else { return }
        let targetMesh = buildCombinedTargetMesh()
        isBusy = true
        let halves = twoHalves
        statusText = halves ? "Đang tìm trục và so phần đầu hai nửa..." : "Đang tìm hướng ghép..."
        DispatchQueue.global(qos: .userInitiated).async {
            let res = halves ? HalfCylinderMerge.align(source: srcMesh, target: targetMesh)
                : MeshAlignEngine.autoAlignGlobal(source: srcMesh, target: targetMesh)
            let colors = res.flatMap { candidate -> [SIMD4<Float>]? in
                guard candidate.usable else { return nil }
                return MeshAlignEngine.distanceColors(source: srcMesh, target: targetMesh, pose: candidate.transform)
            }
            DispatchQueue.main.async {
                isBusy = false
                guard let res, let colors else {
                    statusText = halves ? "Chưa xác định chắc góc trụ. Chấm 3–4 cặp, ưu tiên đầu lệch."
                        : "Chưa đủ chi tiết. Chấm 3–4 cặp hoặc thử Hai nửa trụ."
                    return
                }
                statusText = ""
                candidateResult = res
                buildPreviewScene(alignedSource: srcMesh, transform: res.transform, colors: colors)
                step = .preview
            }
        }
    }

    private func restoreAlignment(_ result: AlignmentResult) {
        guard let mesh = currentSrcMesh else { return }
        let target = buildCombinedTargetMesh()
        isBusy = true
        DispatchQueue.global(qos: .userInitiated).async {
            let colors = MeshAlignEngine.distanceColors(source: mesh, target: target, pose: result.transform)
            DispatchQueue.main.async {
                isBusy = false
                beforeFine = nil
                candidateResult = result
                statusText = ""
                buildPreviewScene(alignedSource: mesh, transform: result.transform, colors: colors)
            }
        }
    }

    private func runRefineFineOnly() {
        guard let srcMesh = currentSrcMesh, let cur = candidateResult else { return }
        let targetMesh = buildCombinedTargetMesh()
        isBusy = true
        statusText = "Đang chạy thêm vòng tinh (Fine ICP)..."
        DispatchQueue.global(qos: .userInitiated).async {
            let res = MeshAlignEngine.refineFineOnly(source: srcMesh, target: targetMesh, initTransform: cur.transform, guide: cur.guide)
            let colors = res.flatMap { candidate -> [SIMD4<Float>]? in
                guard candidate.usable else { return nil }
                return MeshAlignEngine.distanceColors(source: srcMesh, target: targetMesh, pose: candidate.transform)
            }
            DispatchQueue.main.async {
                isBusy = false
                guard let res, let colors, res.rmsMM + 0.001 < cur.rmsMM, res.inlierRatio >= cur.inlierRatio * 0.75 else {
                    statusText = "Giữ góc cũ vì khớp tinh chưa cải thiện đủ"
                    return
                }
                statusText = ""
                beforeFine = cur
                candidateResult = res
                buildPreviewScene(alignedSource: srcMesh, transform: res.transform, colors: colors)
            }
        }
    }

    private func runAlignmentICP(exact: Bool = false) {
        guard let srcMesh = currentSrcMesh,
              pickedBasePts.count >= 3,
              pickedBasePts.count == pickedSrcPts.count else { return }

        guard let initXF = MeshAlignEngine.solveRigidFromPoints(src: pickedSrcPts, dst: pickedBasePts) else {
            statusText = "3 điểm gần thẳng hàng quá — hãy chấm lại rộng hơn"
            return
        }

        let guide = MergeGuide(seed: initXF, halves: twoHalves, source: pickedSrcPts, target: pickedBasePts)
        guard guide.accepts(initXF) else {
            statusText = "Điểm chấm lệch trên 4 mm RMS. Kiểm tra thứ tự màu và chấm lại."
            return
        }
        let targetMesh = buildCombinedTargetMesh()
        isBusy = true
        statusText = exact ? "Đang kiểm tra điểm chấm..." : "Đang khớp có giữ điểm chấm..."
        DispatchQueue.global(qos: .userInitiated).async {
            let res = MeshAlignEngine.alignPicked(source: srcMesh, target: targetMesh, guide: guide, exact: exact)

            let colors = res.flatMap { candidate -> [SIMD4<Float>]? in
                guard candidate.usable else { return nil }
                return MeshAlignEngine.distanceColors(source: srcMesh, target: targetMesh, pose: candidate.transform)
            }
            DispatchQueue.main.async {
                isBusy = false
                guard let res, let colors else {
                    statusText = "Thiếu vùng chung hoặc sai số lớn. Chọn lại các điểm cách xa nhau."
                    return
                }
                statusText = ""
                candidateResult = res
                buildPreviewScene(alignedSource: srcMesh, transform: res.transform, colors: colors)
                step = .preview
            }
        }
    }

    private func buildPreviewScene(alignedSource: MeshData, transform xf: simd_float4x4, colors: [SIMD4<Float>]) {
        let srcWorld = applyTransform(alignedSource, transform: xf)
        var allPts: [SIMD3<Float>] = []
        for item in alignedItems {
            let st = max(1, item.mesh.vertices.count / 3000)
            for i in stride(from: 0, to: item.mesh.vertices.count, by: st) {
                let p4 = item.transform * SIMD4<Float>(item.mesh.vertices[i], 1)
                allPts.append(SIMD3<Float>(p4.x, p4.y, p4.z))
            }
        }
        let stSrc = max(1, srcWorld.vertices.count / 3000)
        for i in stride(from: 0, to: srcWorld.vertices.count, by: stSrc) {
            allPts.append(srcWorld.vertices[i])
        }
        let bounds = computeBoundsCenterAndEyeZ(allPts)
        previewDefaultEyeZ = bounds.eyeZ
        let pair = makeStudioScene(eyePosition: SCNVector3(0, 0, bounds.eyeZ))

        for item in alignedItems {
            let xfm = applyTransform(item.mesh, transform: item.transform)
            if let geo = MeshTrimEngine.makeColoredGeometry(
                mesh: xfm,
                color: .lightGray,
                flip: meshFlip,
                offset: -bounds.centerScn
            ) {
                pair.0.rootNode.addChildNode(SCNNode(geometry: geo))
            }
        }
        if let geoSrc = MeshTrimEngine.makeColoredGeometry(
            mesh: srcWorld,
            color: .white, colors: colors,
            flip: meshFlip,
            offset: -bounds.centerScn
        ) {
            pair.0.rootNode.addChildNode(SCNNode(geometry: geoSrc))
        }

        previewScene = pair.0
        previewEye = pair.1
    }

    private func confirmCurrentAlignment() {
        guard let srcMesh = currentSrcMesh, let res = candidateResult, res.usable else { return }
        alignedItems.append((queueRecords[queueIndex], srcMesh, res.transform))
        queueIndex += 1
        candidateResult = nil
        if queueIndex < queueRecords.count {
            loadNextSourceAndEnterPick()
        } else {
            runFinalFusion()
        }
    }

    private func runFinalFusion() {
        let itemsToFuse = alignedItems.map { (mesh: $0.mesh, transform: $0.transform) }
        let voxel = resolution.voxelSize
        let count = alignedItems.count
        let modeSummary = "Merged \(count) mẫu • \(resolution.rawValue)"
        let df = DateFormatter()
        df.dateFormat = "dd/MM HH:mm"
        let outName = "Merged \(df.string(from: Date()))"

        step = .fusing
        statusText = "Giữ nguyên các file gốc, tạo file hợp nhất mới..."
        // Giải phóng RAM/GPU SceneKit ngay trước khi hòa lưới Sparse TSDF
        baseScene = SCNScene()
        srcScene = SCNScene()
        previewScene = SCNScene()
        currentSrcMesh = nil

        DispatchQueue.global(qos: .userInitiated).async {
            let merged = MeshMergeEngine.fuseMeshes(itemsToFuse, voxelSize: voxel)
            DispatchQueue.main.async {
                guard !merged.vertices.isEmpty else {
                    statusText = "Không thể ghép trọn lưới • Thử voxel lớn hơn hoặc kiểm tra căn chỉnh"
                    step = .select
                    return
                }
                store.saveScan(mesh: merged, modeSummary: modeSummary, customName: outName) { saved in
                    if let saved {
                        onMergedSaved(saved)
                    } else {
                        onClose()
                    }
                }
            }
        }
    }
}
