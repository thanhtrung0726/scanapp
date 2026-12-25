import SwiftUI
import SceneKit
import UIKit
import simd

private enum CADPrepTab: String, CaseIterable {
    case selectFit = "Chọn & Fit"
    case primitivesMeasure = "Hình & Đo"
}

private enum CADInteractMode: String, CaseIterable {
    case orbit = "Xoay"
    case pick = "Chạm vùng"
    case lasso = "Khoanh"
}

private struct CADUndoSnapshot {
    let mesh: MeshData
    let primitives: [CADPrimitive]
}

struct CADPrepView: View {
    let record: SavedScanRecord
    let initialMesh: MeshData
    @ObservedObject var store: ScanLibraryStore
    let onDismiss: () -> Void
    let onSaved: (SavedScanRecord?) -> Void

    @State private var currentMesh: MeshData
    @State private var neighbors: [[Int]] = []
    @State private var selectedMask: [Bool] = []
    @State private var selectedVertexCount = 0

    @State private var primitives: [CADPrimitive] = []
    @State private var selectedPrimitiveIDs: [UUID] = []
    @State private var undoStack: [CADUndoSnapshot] = []

    @State private var activeTab: CADPrepTab = .selectFit
    @State private var interactMode: CADInteractMode = .orbit
    @State private var curvedGrow = false
    @State private var growAngleDeg: Float = 24.0
    @State private var lassoPoints: [CGPoint] = []
    @State private var showCADOverlays = true

    // Candidate fitting & manual override parameters
    @State private var candidateBase: CADPrimitive?
    @State private var candidatePreview: CADPrimitive?
    @State private var d1Text = ""
    @State private var d2Text = ""
    @State private var lenText = ""
    @State private var offsetText = "0"
    @State private var parallelDistText = ""
    @State private var axisLock: CADAxisLock = .free
    @State private var planeRelation: CADPlaneRelation = .none
    @State private var refPlaneID: UUID?

    // SceneKit state
    @State private var scene = SCNScene()
    @State private var eye = SCNNode()
    @State private var meshNode = SCNNode()
    @State private var overlaysNode = SCNNode()
    @State private var centerScn = SIMD3<Float>()
    @State private var defaultEyeZ: Float = 0.35
    @State private var scnProxy = InteractiveSCNProxy()

    @State private var isBusy = false
    @State private var statusText = ""
    @State private var showSaveDialog = false
    @State private var shareItem: ExportedShareItem?
    @State private var hasModified = false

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
        VStack(spacing: 6) {
            topBar
            viewportSection
            statusBanner
            bottomPanel
        }
        .padding(.bottom, 8)
        .onAppear {
            setupScene()
            buildAdjacencyAsync(for: currentMesh)
        }
        .onChange(of: interactMode) { _ in
            lassoPoints = []
        }
        .onChange(of: showCADOverlays) { _ in
            rebuildOverlays()
        }
        .onChange(of: axisLock) { _ in
            recomputeCandidatePreview()
        }
        .onChange(of: planeRelation) { _ in
            recomputeCandidatePreview()
        }
        .onChange(of: refPlaneID) { _ in
            recomputeCandidatePreview()
        }
        .confirmationDialog("Lưu kết quả Chuẩn hóa CAD", isPresented: $showSaveDialog, titleVisibility: .visible) {
            Button("Lưu đè file gốc") { saveOverwrite() }
            Button("Lưu thành bản mới") { saveAsCopy() }
            if !primitives.isEmpty {
                Button("Xuất .STEP SolidWorks") { exportSTEP() }
            }
            Button("Hủy", role: .cancel) {}
        }
        .sheet(item: $shareItem) { item in
            ActivityShareSheet(url: item.url)
        }
    }

    // MARK: - Subviews

    private var topBar: some View {
        HStack {
            Button("Hủy", action: onDismiss)
            Spacer()
            Text("Chuẩn hóa CAD")
                .font(.headline)
            Spacer()
            HStack(spacing: 12) {
                Button {
                    performUndo()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                }
                .disabled(undoStack.isEmpty || isBusy)
                .accessibilityLabel("Hoàn tác")

                Button("Lưu") {
                    showSaveDialog = true
                }
                .fontWeight(.semibold)
                .disabled(isBusy || (!hasModified && primitives.isEmpty))
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(Color(.secondarySystemBackground))
    }

    private var viewportSection: some View {
        ZStack(alignment: .topTrailing) {
            InteractiveSCNView(
                scene: scene,
                pointOfView: eye,
                allowCameraControl: interactMode == .orbit,
                proxy: scnProxy,
                onTapWorld: interactMode == .pick ? { worldPt in
                    handleRegionPick(worldPt)
                } : nil
            )

            if interactMode == .lasso {
                lassoOverlay
            }

            HStack(spacing: 6) {
                Button {
                    showCADOverlays.toggle()
                } label: {
                    Label(showCADOverlays ? "Ẩn khung" : "Hiện khung",
                          systemImage: showCADOverlays ? "eye.fill" : "eye.slash")
                        .font(.caption2.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.black.opacity(0.62))
                        .foregroundStyle(showCADOverlays ? .cyan : .white)
                        .clipShape(Capsule())
                }

                Button {
                    eye.simdTransform = matrix_identity_float4x4
                    eye.position = SCNVector3(0, 0, defaultEyeZ)
                    scnProxy.resetCamera(to: eye)
                } label: {
                    Label("Đặt lại góc", systemImage: "arrow.counterclockwise")
                        .font(.caption2.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.black.opacity(0.62))
                        .foregroundStyle(.white)
                        .clipShape(Capsule())
                }
            }
            .padding(8)

            if isBusy {
                ProgressView()
                    .padding(18)
                    .background(Color.black.opacity(0.65))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .tint(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    private var lassoOverlay: some View {
        Canvas { ctx, _ in
            guard lassoPoints.count >= 2 else { return }
            var path = Path()
            path.addLines(lassoPoints)
            if lassoPoints.count >= 3 { path.closeSubpath() }
            ctx.fill(path, with: .color(Color.orange.opacity(0.24)))
            ctx.stroke(path, with: .color(Color.orange), lineWidth: 2.2)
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
                    applyLassoSelection()
                }
        )
    }

    private var statusBanner: some View {
        let defaultText = selectedVertexCount > 0
            ? "Đang chọn \(selectedVertexCount) đỉnh • \(primitives.count) hình CAD"
            : "\(currentMesh.indices.count / 3) mặt • \(primitives.count) hình CAD"
        return Text(statusText.isEmpty ? defaultText : statusText)
            .font(.caption.monospacedDigit())
            .lineLimit(1)
            .minimumScaleFactor(0.72)
            .padding(.horizontal)
    }

    private var bottomPanel: some View {
        VStack(spacing: 8) {
            Picker("Tab", selection: $activeTab) {
                ForEach(CADPrepTab.allCases, id: \.self) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)

            if activeTab == .selectFit {
                selectFitPanel
            } else {
                primitivesMeasurePanel
            }
        }
        .disabled(isBusy)
    }

    private var selectFitPanel: some View {
        VStack(spacing: 8) {
            if let cand = candidatePreview {
                candidateParameterCard(cand)
            } else {
                interactModeBar
                if interactMode == .pick {
                    pickSettingsRow
                }
                fitButtonsRow
            }
        }
        .padding(.horizontal)
    }

    private var interactModeBar: some View {
        HStack(spacing: 8) {
            Picker("Chế độ", selection: $interactMode) {
                ForEach(CADInteractMode.allCases, id: \.self) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.segmented)

            Button {
                clearSelection()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(selectedVertexCount > 0 ? .orange : .secondary)
            }
            .disabled(selectedVertexCount == 0)
            .accessibilityLabel("Xóa vùng chọn")
        }
    }

    private var pickSettingsRow: some View {
        HStack(spacing: 8) {
            Button(curvedGrow ? "Cong" : "Phẳng") {
                curvedGrow.toggle()
            }
            .font(.caption.bold())
            .buttonStyle(.borderedProminent)
            .tint(curvedGrow ? .purple : .blue)

            Text(String(format: "%.0f°", growAngleDeg))
                .font(.caption.monospacedDigit())
                .frame(width: 32, alignment: .trailing)

            Slider(value: $growAngleDeg, in: 10...50, step: 1)
        }
    }

    private var fitButtonsRow: some View {
        HStack(spacing: 8) {
            ForEach(CADPrimitiveKind.allCases) { kind in
                Button {
                    runFit(kind)
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: kind.systemImage)
                            .font(.subheadline.weight(.semibold))
                        Text(kind.rawValue)
                            .font(.caption2.bold())
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)
                .tint(selectedVertexCount >= 10 ? .orange : .gray)
                .disabled(selectedVertexCount < 10)
            }
        }
    }

    private func candidateParameterCard(_ cand: CADPrimitive) -> some View {
        let planeRefs = primitives.filter { $0.kind == .plane }
        return VStack(spacing: 8) {
            HStack {
                Label("\(cand.kind.rawValue) • RMS \(String(format: "%.2f", cand.rmsMM)) mm", systemImage: cand.kind.systemImage)
                    .font(.caption.bold())
                    .foregroundStyle(.cyan)
                Spacer()
                Button("Cập nhật") {
                    dismissKeyboard()
                    recomputeCandidatePreview()
                }
                .font(.caption.bold())
                Button("Xong") {
                    dismissKeyboard()
                }
                .font(.caption)
            }

            parameterFieldsGrid(cand.kind)

            HStack(spacing: 8) {
                Menu {
                    ForEach(CADAxisLock.allCases) { lock in
                        Button(lock.rawValue) { axisLock = lock }
                    }
                } label: {
                    Text("Trục: \(axisLock.rawValue)")
                        .font(.caption2.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color(.tertiarySystemFill))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }

                if !planeRefs.isEmpty && cand.kind != .sphere {
                    Menu {
                        ForEach(CADPlaneRelation.allCases) { rel in
                            Button(rel.rawValue) {
                                planeRelation = rel
                                if rel != .none && refPlaneID == nil {
                                    refPlaneID = planeRefs.first?.id
                                }
                            }
                        }
                    } label: {
                        Text(planeRelation.rawValue)
                            .font(.caption2.bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color(.tertiarySystemFill))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }

                    if planeRelation != .none {
                        Menu {
                            ForEach(planeRefs) { pl in
                                Button(pl.name) { refPlaneID = pl.id }
                            }
                        } label: {
                            let label = planeRefs.first(where: { $0.id == refPlaneID })?.name ?? planeRefs[0].name
                            Text(label)
                                .font(.caption2.bold())
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(Color(.tertiarySystemFill))
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
                Spacer()
            }

            HStack(spacing: 8) {
                Button("Hủy") {
                    dismissKeyboard()
                    cancelCandidate()
                }
                .buttonStyle(.bordered)
                .frame(maxWidth: .infinity)

                Button("Chỉ lưu khung") {
                    dismissKeyboard()
                    commitCandidate(snapToMesh: false)
                }
                .buttonStyle(.bordered)
                .tint(.cyan)
                .frame(maxWidth: .infinity)

                Button("Ép mesh & Lưu") {
                    dismissKeyboard()
                    commitCandidate(snapToMesh: true)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .frame(maxWidth: .infinity)
            }
            .font(.caption.bold())
        }
        .padding(10)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder
    private func parameterFieldsGrid(_ kind: CADPrimitiveKind) -> some View {
        switch kind {
        case .plane:
            HStack(spacing: 8) {
                paramField("Dịch pháp tuyến (mm)", text: $offsetText)
                if planeRelation == .parallel {
                    paramField("Cách mặt chuẩn (mm)", text: $parallelDistText)
                }
            }
        case .cylinder:
            HStack(spacing: 8) {
                paramField("Đường kính Ø (mm)", text: $d1Text)
                paramField("Chiều dài L (mm)", text: $lenText)
            }
        case .sphere:
            HStack(spacing: 8) {
                paramField("Đường kính Ø (mm)", text: $d1Text)
            }
        case .cone:
            HStack(spacing: 8) {
                paramField("Ø nhỏ (mm)", text: $d1Text)
                paramField("Ø lớn (mm)", text: $d2Text)
                paramField("Dài L (mm)", text: $lenText)
            }
        }
    }

    private func paramField(_ title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            TextField("mm", text: text)
                .keyboardType(.decimalPad)
                .textFieldStyle(.roundedBorder)
                .font(.caption.monospacedDigit())
        }
    }

    private var primitivesMeasurePanel: some View {
        VStack(spacing: 8) {
            if let meas = activeMeasurement {
                VStack(alignment: .leading, spacing: 2) {
                    Text(meas.title)
                        .font(.caption.bold())
                        .foregroundStyle(.yellow)
                    ForEach(meas.lines, id: \.self) { line in
                        Text(line)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.primary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(Color.yellow.opacity(0.14))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            if primitives.isEmpty {
                Text("Chưa có hình chuẩn nào. Chuyển sang 'Chọn & Fit' để chọn mặt phẳng, trụ, cầu hoặc côn.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.vertical, 10)
            } else {
                ScrollView {
                    VStack(spacing: 5) {
                        ForEach(primitives) { prim in
                            primitiveRow(prim)
                        }
                    }
                }
                .frame(maxHeight: 132)
            }

            HStack(spacing: 8) {
                Button("Căn trục XYZ") {
                    applyWorldAlign()
                }
                .buttonStyle(.borderedProminent)
                .tint(.blue)
                .disabled(!canAlignXYZ)
                .font(.caption.bold())

                Button("Mịn giữ cạnh") {
                    applyFeatureSmooth()
                }
                .buttonStyle(.bordered)
                .font(.caption.bold())

                Button("Xuất .STEP") {
                    exportSTEP()
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .disabled(primitives.isEmpty)
                .font(.caption.bold())
            }
        }
        .padding(.horizontal)
    }

    private func primitiveRow(_ prim: CADPrimitive) -> some View {
        let selIdx = selectedPrimitiveIDs.firstIndex(of: prim.id)
        return HStack(spacing: 8) {
            Button {
                togglePrimitiveSelection(prim.id)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: prim.kind.systemImage)
                        .foregroundStyle(selIdx != nil ? .yellow : .cyan)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(prim.name)
                            .font(.caption.bold())
                            .foregroundStyle(.primary)
                        Text(prim.shortSummary)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    if let idx = selIdx {
                        Text("#\(idx + 1)")
                            .font(.caption2.bold())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.yellow)
                            .foregroundStyle(.black)
                            .clipShape(Capsule())
                    }
                }
            }
            .buttonStyle(.plain)

            Button(role: .destructive) {
                deletePrimitive(prim.id)
            } label: {
                Image(systemName: "trash")
                    .font(.caption)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.red)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(selIdx != nil ? Color.yellow.opacity(0.16) : Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Computed Helpers

    private var activeMeasurement: CADMeasurement? {
        guard selectedPrimitiveIDs.count == 2,
              let a = primitives.first(where: { $0.id == selectedPrimitiveIDs[0] }),
              let b = primitives.first(where: { $0.id == selectedPrimitiveIDs[1] }) else {
            return nil
        }
        return CADMeasureEngine.measure(a, b)
    }

    private var canAlignXYZ: Bool {
        guard let firstID = selectedPrimitiveIDs.first,
              let first = primitives.first(where: { $0.id == firstID }) else { return false }
        return first.kind == .plane
    }

    private func parseMM(_ text: String) -> Float? {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        guard !cleaned.isEmpty, let val = Float(cleaned), val.isFinite else { return nil }
        return val
    }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    // MARK: - Scene & Mesh Operations

    private func setupScene() {
        let built = makeStudioScene()
        let newScene = built.0
        let newEye = built.1
        let mNode = SCNNode()
        let oNode = SCNNode()
        newScene.rootNode.addChildNode(mNode)
        newScene.rootNode.addChildNode(oNode)

        let bounds = computeBoundsCenterAndEyeZ(currentMesh.vertices)
        centerScn = bounds.centerScn
        defaultEyeZ = bounds.eyeZ
        newEye.position = SCNVector3(0, 0, bounds.eyeZ)

        scene = newScene
        eye = newEye
        meshNode = mNode
        overlaysNode = oNode
        selectedMask = [Bool](repeating: false, count: currentMesh.vertices.count)
        selectedVertexCount = 0
        refreshMeshGeometry()
        rebuildOverlays()
    }

    private func buildAdjacencyAsync(for mesh: MeshData) {
        DispatchQueue.global(qos: .userInitiated).async {
            let adj = CADRegionSelector.buildVertexNeighbors(mesh)
            DispatchQueue.main.async {
                neighbors = adj
            }
        }
    }

    private func refreshMeshGeometry() {
        let geo = CADRegionSelector.makeSelectionGeometry(
            mesh: currentMesh,
            selectedMask: selectedMask,
            flip: meshFlip,
            offset: -centerScn
        )
        SCNTransaction.begin()
        SCNTransaction.animationDuration = 0
        meshNode.geometry = geo
        SCNTransaction.commit()
    }

    private func rebuildOverlays() {
        for c in overlaysNode.childNodes { c.removeFromParentNode() }
        guard showCADOverlays else { return }

        for prim in primitives {
            let isSel = selectedPrimitiveIDs.contains(prim.id)
            let node = CADOverlayBuilder.makePrimitiveOverlayNode(
                prim,
                centerScn: centerScn,
                isPreview: false,
                isSelected: isSel
            )
            overlaysNode.addChildNode(node)
        }

        if let cand = candidatePreview {
            let previewNode = CADOverlayBuilder.makePrimitiveOverlayNode(
                cand,
                centerScn: centerScn,
                isPreview: true,
                isSelected: false
            )
            overlaysNode.addChildNode(previewNode)
        }

        if let meas = activeMeasurement,
           let s = meas.segmentStart,
           let e = meas.segmentEnd,
           let lineNode = CADOverlayBuilder.makeMeasurementLineNode(start: s, end: e, centerScn: centerScn) {
            overlaysNode.addChildNode(lineNode)
        }
    }

    private func clearSelection() {
        selectedMask = [Bool](repeating: false, count: currentMesh.vertices.count)
        selectedVertexCount = 0
        refreshMeshGeometry()
        statusText = "Đã xóa vùng chọn"
    }

    private func handleRegionPick(_ worldPt: SCNVector3) {
        let hitOrig = meshFlip(SIMD3<Float>(worldPt.x, worldPt.y, worldPt.z) + centerScn)
        let meshCopy = currentMesh
        let adjCopy = neighbors
        let ang = growAngleDeg
        let curved = curvedGrow
        isBusy = true
        statusText = "Đang lan vùng..."

        DispatchQueue.global(qos: .userInitiated).async {
            let adj = adjCopy.count == meshCopy.vertices.count
                ? adjCopy
                : CADRegionSelector.buildVertexNeighbors(meshCopy)
            guard let seed = CADRegionSelector.findNearestVertex(meshCopy, to: hitOrig) else {
                DispatchQueue.main.async {
                    isBusy = false
                    statusText = "Không tìm thấy đỉnh gần điểm chạm"
                }
                return
            }
            let mask = CADRegionSelector.growRegion(
                mesh: meshCopy,
                neighbors: adj,
                seedVertex: seed,
                angleThresholdDeg: ang,
                curvedMode: curved
            )
            let count = mask.reduce(0) { $0 + ($1 ? 1 : 0) }
            DispatchQueue.main.async {
                neighbors = adj
                selectedMask = mask
                selectedVertexCount = count
                isBusy = false
                refreshMeshGeometry()
                statusText = "Đã chọn \(count) đỉnh • Bấm Phẳng / Trụ / Cầu / Côn"
            }
        }
    }

    private func applyLassoSelection() {
        let poly = lassoPoints
        lassoPoints = []
        guard poly.count >= 3 else { return }

        let mask = CADRegionSelector.selectByLasso(
            mesh: currentMesh,
            polygon: poly,
            centerScn: centerScn,
            project: { scnPos in scnProxy.projectPoint(scnPos) }
        )
        let count = mask.reduce(0) { $0 + ($1 ? 1 : 0) }
        guard count > 0 else {
            statusText = "Không có đỉnh nào trong vùng khoanh"
            return
        }
        selectedMask = mask
        selectedVertexCount = count
        refreshMeshGeometry()
        statusText = "Đã khoanh \(count) đỉnh • Bấm Phẳng / Trụ / Cầu / Côn"
    }

    // MARK: - Fitting & Manual Overrides

    private func runFit(_ kind: CADPrimitiveKind) {
        guard selectedVertexCount >= 10 else { return }
        let meshCopy = currentMesh
        let maskCopy = selectedMask
        isBusy = true
        statusText = "Đang fit \(kind.rawValue)..."

        DispatchQueue.global(qos: .userInitiated).async {
            let fitted: CADPrimitive?
            switch kind {
            case .plane: fitted = CADPrimitiveFitter.fitPlane(mesh: meshCopy, mask: maskCopy)
            case .cylinder: fitted = CADPrimitiveFitter.fitCylinder(mesh: meshCopy, mask: maskCopy)
            case .sphere: fitted = CADPrimitiveFitter.fitSphere(mesh: meshCopy, mask: maskCopy)
            case .cone: fitted = CADPrimitiveFitter.fitCone(mesh: meshCopy, mask: maskCopy)
            }
            DispatchQueue.main.async {
                isBusy = false
                guard var prim = fitted else {
                    statusText = "Vùng chọn chưa đủ rõ để fit \(kind.rawValue)"
                    return
                }
                let nextIdx = primitives.filter { $0.kind == kind }.count + 1
                prim.name = "\(kind.defaultPrefix) \(nextIdx)"
                candidateBase = prim
                candidatePreview = prim
                axisLock = .free
                planeRelation = .none
                refPlaneID = primitives.first(where: { $0.kind == .plane })?.id
                offsetText = "0"
                parallelDistText = ""
                switch kind {
                case .plane:
                    d1Text = ""; d2Text = ""; lenText = ""
                case .cylinder:
                    d1Text = String(format: "%.2f", prim.diameterMM)
                    d2Text = ""
                    lenText = String(format: "%.1f", prim.lengthMM)
                case .sphere:
                    d1Text = String(format: "%.2f", prim.diameterMM)
                    d2Text = ""; lenText = ""
                case .cone:
                    d1Text = String(format: "%.2f", prim.diameterMM)
                    d2Text = String(format: "%.2f", prim.diameter2MM)
                    lenText = String(format: "%.1f", prim.lengthMM)
                }
                interactMode = .orbit
                rebuildOverlays()
                statusText = "Đã fit \(prim.name) • Nhập lại số đo thực tế nếu cần"
            }
        }
    }

    private func recomputeCandidatePreview() {
        guard let base = candidateBase else { return }
        let refPlane = primitives.first(where: { $0.id == refPlaneID && $0.kind == .plane })
        let updated = CADPrimitiveFitter.applyManualOverrides(
            base: base,
            mesh: currentMesh,
            mask: selectedMask,
            d1MM: parseMM(d1Text),
            d2MM: parseMM(d2Text),
            lengthMM: parseMM(lenText),
            planeOffsetMM: parseMM(offsetText) ?? 0,
            axisLock: axisLock,
            planeRelation: planeRelation,
            refPlane: refPlane,
            parallelDistanceMM: parseMM(parallelDistText)
        )
        candidatePreview = updated
        rebuildOverlays()
    }

    private func cancelCandidate() {
        candidateBase = nil
        candidatePreview = nil
        rebuildOverlays()
        statusText = "Đã hủy bản nháp"
    }

    private func commitCandidate(snapToMesh: Bool) {
        recomputeCandidatePreview()
        guard let finalPrim = candidatePreview else { return }
        pushUndo()
        primitives.append(finalPrim)
        selectedPrimitiveIDs = [finalPrim.id]
        hasModified = true

        if !snapToMesh {
            candidateBase = nil
            candidatePreview = nil
            rebuildOverlays()
            statusText = "Đã lưu khung \(finalPrim.name)"
            return
        }

        let meshCopy = currentMesh
        let maskCopy = selectedMask
        let adjCopy = neighbors
        isBusy = true
        statusText = "Đang ép mesh về \(finalPrim.name)..."
        DispatchQueue.global(qos: .userInitiated).async {
            let adj = adjCopy.count == meshCopy.vertices.count
                ? adjCopy
                : CADRegionSelector.buildVertexNeighbors(meshCopy)
            let snapped = CADMeshEditor.snapMesh(
                mesh: meshCopy,
                mask: maskCopy,
                neighbors: adj,
                to: finalPrim,
                featherRings: 2
            )
            DispatchQueue.main.async {
                neighbors = adj
                currentMesh = snapped
                candidateBase = nil
                candidatePreview = nil
                selectedMask = [Bool](repeating: false, count: snapped.vertices.count)
                selectedVertexCount = 0
                isBusy = false
                refreshMeshGeometry()
                rebuildOverlays()
                statusText = "Đã ép \(finalPrim.name) chuẩn vào lưới"
            }
        }
    }

    // MARK: - Primitive List, Alignment & Smoothing

    private func togglePrimitiveSelection(_ id: UUID) {
        if let idx = selectedPrimitiveIDs.firstIndex(of: id) {
            selectedPrimitiveIDs.remove(at: idx)
        } else {
            if selectedPrimitiveIDs.count >= 2 { selectedPrimitiveIDs.removeFirst() }
            selectedPrimitiveIDs.append(id)
        }
        rebuildOverlays()
    }

    private func deletePrimitive(_ id: UUID) {
        pushUndo()
        primitives.removeAll { $0.id == id }
        selectedPrimitiveIDs.removeAll { $0 == id }
        rebuildOverlays()
        statusText = "Đã xóa hình CAD"
    }

    private func applyWorldAlign() {
        guard let firstID = selectedPrimitiveIDs.first,
              let basePlane = primitives.first(where: { $0.id == firstID && $0.kind == .plane }) else {
            statusText = "Chọn 1 Mặt phẳng trước để ép làm Z = 0"
            return
        }
        let sec: CADPrimitive? = selectedPrimitiveIDs.count >= 2
            ? primitives.first(where: { $0.id == selectedPrimitiveIDs[1] })
            : nil

        pushUndo()
        let result = CADMeshEditor.alignWorld(
            mesh: currentMesh,
            primitives: primitives,
            basePlane: basePlane,
            secondary: sec
        )
        currentMesh = result.0
        primitives = result.1
        hasModified = true

        let bounds = computeBoundsCenterAndEyeZ(currentMesh.vertices)
        centerScn = bounds.centerScn
        defaultEyeZ = bounds.eyeZ
        eye.simdTransform = matrix_identity_float4x4
        eye.position = SCNVector3(0, 0, bounds.eyeZ)
        scnProxy.resetCamera(to: eye)

        refreshMeshGeometry()
        rebuildOverlays()
        statusText = sec != nil
            ? "Đã căn \(basePlane.name) → Z=0 & \(sec!.name)"
            : "Đã căn \(basePlane.name) → Top Plane (Z=0)"
    }

    private func applyFeatureSmooth() {
        pushUndo()
        let meshCopy = currentMesh
        let adjCopy = neighbors
        isBusy = true
        statusText = "Đang làm mịn giữ cạnh..."
        DispatchQueue.global(qos: .userInitiated).async {
            let adj = adjCopy.count == meshCopy.vertices.count
                ? adjCopy
                : CADRegionSelector.buildVertexNeighbors(meshCopy)
            let smoothed = CADMeshEditor.featurePreservingSmooth(
                mesh: meshCopy,
                neighbors: adj,
                iterations: 2,
                sharpnessDeg: 28.0
            )
            DispatchQueue.main.async {
                neighbors = adj
                currentMesh = smoothed
                hasModified = true
                isBusy = false
                refreshMeshGeometry()
                statusText = "Đã làm mịn giữ cạnh sắc"
            }
        }
    }

    // MARK: - Undo, Save & STEP Export

    private func pushUndo() {
        undoStack.append(CADUndoSnapshot(mesh: currentMesh, primitives: primitives))
        if undoStack.count > 8 { undoStack.removeFirst() }
    }

    private func performUndo() {
        guard let snap = undoStack.popLast() else { return }
        currentMesh = snap.mesh
        primitives = snap.primitives
        selectedPrimitiveIDs.removeAll { id in !primitives.contains(where: { $0.id == id }) }
        selectedMask = [Bool](repeating: false, count: currentMesh.vertices.count)
        selectedVertexCount = 0
        candidateBase = nil
        candidatePreview = nil
        let bounds = computeBoundsCenterAndEyeZ(currentMesh.vertices)
        centerScn = bounds.centerScn
        defaultEyeZ = bounds.eyeZ
        refreshMeshGeometry()
        rebuildOverlays()
        statusText = "Đã hoàn tác"
    }

    private func saveOverwrite() {
        isBusy = true
        store.updateScan(id: record.id, mesh: currentMesh) { updated in
            isBusy = false
            onSaved(updated ?? record)
        }
    }

    private func saveAsCopy() {
        isBusy = true
        store.saveScan(mesh: currentMesh, modeSummary: record.modeSummary, customName: "\(record.name) (CAD)") { created in
            isBusy = false
            onSaved(created)
        }
    }

    private func exportSTEP() {
        let prims = primitives
        let baseName = record.name
        isBusy = true
        statusText = "Đang xuất .STEP cho SolidWorks..."
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let url = try CADStepExporter.exportSTEP(primitives: prims, baseName: baseName)
                DispatchQueue.main.async {
                    isBusy = false
                    statusText = "Đã xuất \(url.lastPathComponent)"
                    shareItem = ExportedShareItem(url: url)
                }
            } catch {
                DispatchQueue.main.async {
                    isBusy = false
                    statusText = "Lỗi xuất STEP: \(error.localizedDescription)"
                }
            }
        }
    }
}
