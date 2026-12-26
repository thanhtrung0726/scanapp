import SwiftUI
import SceneKit
import UIKit
import simd

// MARK: - Enums & Undo Snapshot

private enum CADPrepTab: String, CaseIterable {
    case selectFit = "Chọn & Fit"
    case primitivesMeasure = "Hình & Đo"
}

private enum CADInteractMode: String, CaseIterable {
    case orbit = "Xoay"
    case pick = "1 chạm Fit"
    case lasso = "Khoanh"
}

private enum CADEditTab: String, CaseIterable {
    case locked = "Khóa hình"
    case freeXYZ = "Tự do XYZ"
    case scale = "Scale thật"
}

private enum CADLockedParam: String, Identifiable {
    case slideAxis = "Trượt trục"
    case diameter = "Ø"
    case topEnd = "Đầu +"
    case bottomEnd = "Đầu -"
    case diameter2 = "Ø lớn"
    case widthU = "Rộng U"
    case lengthV = "Dài V"

    var id: String { rawValue }
}

private enum CADFreeParam: String, CaseIterable, Identifiable {
    case moveX = "X"
    case moveY = "Y"
    case moveZ = "Z"
    case rotX = "RX"
    case rotY = "RY"
    case rotZ = "RZ"

    var id: String { rawValue }
    var isRotation: Bool {
        self == .rotX || self == .rotY || self == .rotZ
    }
}

private enum CADScaleRef: String, Identifiable {
    case diameter = "Ø"
    case length = "L"
    case diameter2 = "Ø lớn"
    case parallelDist = "Cách mặt"

    var id: String { rawValue }
}

private struct CADUndoSnapshot {
    let mesh: MeshData
    let primitives: [CADPrimitive]
}

// MARK: - Horizontal Ruler Scrubber ("Dải băng chuyền")

struct RulerScrubberView: View {
    let label: String
    let value: Float
    let unit: String
    let step: Float
    let stepOptions: [Float]
    var accentColor: Color = .yellow
    let onSelectStep: (Float) -> Void
    let onDelta: (Float) -> Void
    let onTapValue: () -> Void

    @State private var dragAccumPt: CGFloat = 0
    @State private var visualOffsetPt: CGFloat = 0
    @State private var stepResidualPt: CGFloat = 0
    @State private var haptic = UIImpactFeedbackGenerator(style: .light)

    private let ptsPerStep: CGFloat = 10.0

    var body: some View {
        VStack(spacing: 5) {
            HStack(spacing: 6) {
                Text(label)
                    .font(.caption2.bold())
                    .foregroundStyle(accentColor)
                    .lineLimit(1)

                Spacer()

                Button(action: onTapValue) {
                    Text(formattedValue)
                        .font(.caption.bold().monospacedDigit())
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3)
                        .background(accentColor.opacity(0.22))
                        .foregroundStyle(accentColor)
                        .overlay(Capsule().stroke(accentColor.opacity(0.55), lineWidth: 1))
                        .clipShape(Capsule())
                }
                .accessibilityLabel("Nhập số chính xác")

                Spacer()

                HStack(spacing: 3) {
                    ForEach(stepOptions, id: \.self) { opt in
                        Button {
                            onSelectStep(opt)
                        } label: {
                            Text(stepLabel(opt))
                                .font(.system(size: 10, weight: abs(step - opt) < 1e-4 ? .bold : .regular, design: .monospaced))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 3)
                                .background(abs(step - opt) < 1e-4 ? accentColor : Color(.tertiarySystemFill))
                                .foregroundStyle(abs(step - opt) < 1e-4 ? .white : .primary)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                    }
                }
            }

            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.black.opacity(0.45))

                Canvas { ctx, size in
                    let midX = size.width * 0.5
                    let spacing = ptsPerStep
                    let shift = visualOffsetPt.truncatingRemainder(dividingBy: spacing * 5)
                    var x = midX + shift
                    while x > -spacing * 5 { x -= spacing * 5 }

                    var tickIdx = 0
                    while x <= size.width + spacing * 5 {
                        let isMajor = (tickIdx % 5 == 0)
                        let h: CGFloat = isMajor ? size.height * 0.56 : size.height * 0.30
                        let yTop = (size.height - h) * 0.5
                        var path = Path()
                        path.move(to: CGPoint(x: x, y: yTop))
                        path.addLine(to: CGPoint(x: x, y: yTop + h))
                        let distRatio = min(1.0, abs(x - midX) / max(1.0, midX))
                        let alpha = (isMajor ? 0.85 : 0.42) * (1.0 - distRatio * 0.65)
                        ctx.stroke(path, with: .color(.white.opacity(alpha)), lineWidth: isMajor ? 1.5 : 1.0)
                        x += spacing
                        tickIdx += 1
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))

                // Kim chỉ màu theo trục đang chọn
                Rectangle()
                    .fill(accentColor)
                    .frame(width: 2.5, height: 34)
                    .shadow(color: accentColor.opacity(0.65), radius: 2)
            }
            .frame(height: 44)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { val in
                        if dragAccumPt == 0 {
                            haptic.prepare()
                        }
                        let deltaPt = val.translation.width - dragAccumPt
                        dragAccumPt = val.translation.width
                        visualOffsetPt += deltaPt
                        stepResidualPt += deltaPt

                        let wholeSteps = Int((stepResidualPt / ptsPerStep).rounded(.towardZero))
                        if wholeSteps != 0 {
                            let applied = Float(wholeSteps) * step
                            stepResidualPt -= CGFloat(wholeSteps) * ptsPerStep
                            onDelta(applied)
                            haptic.impactOccurred()
                        }
                    }
                    .onEnded { _ in
                        dragAccumPt = 0
                        stepResidualPt = 0
                    }
            )
        }
    }

    private var formattedValue: String {
        if unit == "°" {
            return String(format: "%.1f°", value)
        }
        return String(format: "%.2f %@", value, unit)
    }

    private func stepLabel(_ v: Float) -> String {
        if v < 1.0 { return String(format: "%.1f", v) }
        return String(format: "%.0f", v)
    }
}

// MARK: - Main CAD Prep View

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
    @State private var pickedSeeds: [Int] = []

    @State private var primitives: [CADPrimitive] = []
    @State private var selectedPrimitiveIDs: [UUID] = []
    @State private var undoStack: [CADUndoSnapshot] = []
    @State private var redoStack: [CADUndoSnapshot] = []

    @State private var activeTab: CADPrepTab = .selectFit
    @State private var activeShapeKind: CADPrimitiveKind = .cylinder
    @State private var interactMode: CADInteractMode = .pick
    @State private var lassoPoints: [CGPoint] = []
    @State private var showCADOverlays = true

    // Candidate fitting & editor states
    @State private var candidateBase: CADPrimitive?
    @State private var candidatePreview: CADPrimitive?
    @State private var editTab: CADEditTab = .locked
    @State private var lockedParam: CADLockedParam = .slideAxis
    @State private var freeParam: CADFreeParam = .moveZ
    @State private var useLocalFrame = true
    @State private var linearStepMM: Float = 1.0
    @State private var angleStepDeg: Float = 1.0
    @State private var lockedSlideAccumMM: Float = 0
    @State private var lockedTopAccumMM: Float = 0
    @State private var lockedBotAccumMM: Float = 0
    @State private var freeMoveAccumMM = SIMD3<Float>()
    @State private var freeRotAccumDeg = SIMD3<Float>()
    @State private var cachedFitSamplePts: [SIMD3<Float>] = []

    // Axis/plane constraints
    @State private var axisLock: CADAxisLock = .free
    @State private var planeRelation: CADPlaneRelation = .none
    @State private var refPlaneID: UUID?

    // Real scale calibration
    @State private var scaleRef: CADScaleRef = .diameter
    @State private var scaleInputText = ""

    // Exact numeric alert for ruler value tap
    @State private var showExactValueAlert = false
    @State private var exactValueTitle = ""
    @State private var exactValueText = ""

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
    @State private var contactPlane: CADPrimitive?
    @State private var showSection = false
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
        _primitives = State(initialValue: initialMesh.primitives)
        var geometry = initialMesh
        geometry.primitives = []
        _currentMesh = State(initialValue: geometry)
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
        .onChange(of: editTab) { _ in
            rebuildOverlays()
        }
        .onChange(of: scaleRef) { _ in
            syncScalePlaceholder()
        }
        .confirmationDialog("Lưu kết quả Chuẩn hóa CAD", isPresented: $showSaveDialog, titleVisibility: .visible) {
            Button("Lưu đè file gốc") { saveOverwrite() }
            Button("Lưu thành bản mới") { saveAsCopy() }
            if !primitives.isEmpty {
                Button("STEP hình tham chiếu • SolidWorks") { exportSTEP() }
            }
            Button("Hủy", role: .cancel) {}
        }
        .alert(exactValueTitle, isPresented: $showExactValueAlert) {
            TextField("Giá trị", text: $exactValueText)
                .keyboardType(.decimalPad)
            Button("Áp dụng") { applyExactValueFromAlert() }
            Button("Hủy", role: .cancel) {}
        }
        .sheet(item: $contactPlane) { ref in
            ContactPartWorkshop(mesh: currentMesh, mask: selectedMask, plane: ref)
        }
        .sheet(isPresented: $showSection) {
            SectionWorkshop(mesh: currentMesh, primitives: primitives)
        }
        .sheet(item: $shareItem) { item in
            ActivityShareSheet(url: item.url)
        }
    }

    // MARK: - Top Bar & Viewport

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

                Button {
                    performRedo()
                } label: {
                    Image(systemName: "arrow.uturn.forward")
                }
                .disabled(redoStack.isEmpty || isBusy)
                .accessibilityLabel("Làm lại")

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
        ZStack {
            InteractiveSCNView(
                scene: scene,
                pointOfView: eye,
                allowCameraControl: interactMode == .orbit,
                proxy: scnProxy,
                onTapWorld: interactMode == .pick ? { worldPt in
                    handleSeedPick(worldPt)
                } : nil
            )

            if interactMode == .lasso {
                lassoOverlay
            }

            // ScanRuler-style floating HUD badge (top-left)
            if let cand = candidatePreview {
                VStack {
                    HStack {
                        floatingCandidateBadge(cand)
                        Spacer()
                    }
                    Spacer()
                }
                .padding(8)
                .allowsHitTesting(false)
            }

            // Overlay buttons (top-right)
            VStack {
                HStack {
                    Spacer()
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
                }
                Spacer()
            }
            .padding(8)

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
    }

    private func floatingCandidateBadge(_ cand: CADPrimitive) -> some View {
        let subtitle: String
        switch cand.kind {
        case .plane:
            subtitle = String(format: "%.1f×%.1f mm", cand.radius1 * 2000, cand.radius2 * 2000)
        case .cylinder:
            subtitle = String(format: "Ø %.2f • L %.1f mm", cand.diameterMM, cand.lengthMM)
        case .sphere:
            subtitle = String(format: "Ø %.2f mm (R %.2f)", cand.diameterMM, cand.radiusMM)
        case .cone:
            subtitle = String(format: "Ø %.1f→%.1f • L %.1f", cand.diameterMM, cand.diameter2MM, cand.lengthMM)
        }
        return VStack(alignment: .leading, spacing: 2) {
            Text(cand.name.uppercased())
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.cyan)
            Text(subtitle)
                .font(.caption.bold().monospacedDigit())
                .foregroundStyle(.white)
            Text(String(format: "RMS %.2f mm • %d chạm", cand.rmsMM, max(1, pickedSeeds.count)))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(cand.rmsMM < 0.8 ? .green : .yellow)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.72))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.cyan.opacity(0.65), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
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
                    if lassoPoints.isEmpty { lassoPoints.append(val.startLocation) }
                    if let last = lassoPoints.last {
                        if hypot(val.location.x - last.x, val.location.y - last.y) >= 4.0 {
                            lassoPoints.append(val.location)
                        }
                    }
                }
                .onEnded { _ in
                    applyLassoFit()
                }
        )
    }

    private var statusBanner: some View {
        let fallback = pickedSeeds.isEmpty
            ? "Chọn loại hình rồi chạm 1 điểm trên mesh để Fit • \(primitives.count) hình CAD"
            : "Đang chọn \(selectedVertexCount) đỉnh (\(pickedSeeds.count) chạm) • Có thể chạm thêm mảnh rời"
        return Text(statusText.isEmpty ? fallback : statusText)
            .font(.caption.monospacedDigit())
            .lineLimit(1)
            .minimumScaleFactor(0.72)
            .padding(.horizontal)
    }

    // MARK: - Bottom Panel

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
            shapeAndModeBar
            if let cand = candidatePreview {
                candidateEditorCard(cand)
            } else {
                Text("Chạm 1 điểm trên \(activeShapeKind.rawValue) để máy tự lan vùng & Fit (mặt bị đứt có thể chạm thêm điểm).")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.vertical, 6)
            }
        }
        .padding(.horizontal)
    }

    private var shapeAndModeBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                ForEach(CADPrimitiveKind.allCases) { kind in
                    Button {
                        if activeShapeKind != kind {
                            activeShapeKind = kind
                            if !pickedSeeds.isEmpty {
                                runSeedFit(kind: kind, seeds: pickedSeeds)
                            } else if selectedVertexCount >= 10 {
                                runMaskFit(kind: kind, mask: selectedMask)
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: kind.systemImage)
                                .font(.caption.weight(.semibold))
                            Text(kind.rawValue)
                                .font(.caption2.bold())
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(activeShapeKind == kind ? Color.blue : Color(.tertiarySystemFill))
                        .foregroundStyle(activeShapeKind == kind ? .white : .primary)
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                    }
                }
            }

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
                        .foregroundStyle((selectedVertexCount > 0 || !pickedSeeds.isEmpty) ? .orange : .secondary)
                }
                .disabled(selectedVertexCount == 0 && pickedSeeds.isEmpty && candidatePreview == nil)
                .accessibilityLabel("Xóa vùng chọn")
            }
        }
    }

    // MARK: - 3-Tab Candidate Editor Card

    private func candidateEditorCard(_ cand: CADPrimitive) -> some View {
        VStack(spacing: 8) {
            Picker("Chỉnh", selection: $editTab) {
                ForEach(CADEditTab.allCases, id: \.self) { t in
                    Text(t.rawValue).tag(t)
                }
            }
            .pickerStyle(.segmented)

            switch editTab {
            case .locked:
                lockedShapeEditor(cand)
            case .freeXYZ:
                freeXYZEditor(cand)
            case .scale:
                realScaleEditor(cand)
            }

            HStack(spacing: 8) {
                Button("Hủy") {
                    dismissKeyboard()
                    cancelCandidate()
                }
                .buttonStyle(.bordered)
                .frame(maxWidth: .infinity)

                if cand.kind == .plane && selectedVertexCount >= 3 {
                    Button("Phôi") { contactPlane = cand }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("Phôi theo vết gãy")
                }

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
        .padding(9)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private func lockedParams(for kind: CADPrimitiveKind) -> [CADLockedParam] {
        switch kind {
        case .cylinder: return [.slideAxis, .diameter, .topEnd, .bottomEnd]
        case .sphere: return [.diameter]
        case .cone: return [.slideAxis, .diameter, .diameter2, .topEnd, .bottomEnd]
        case .plane: return [.slideAxis, .widthU, .lengthV]
        }
    }

    private func lockedShapeEditor(_ cand: CADPrimitive) -> some View {
        let params = lockedParams(for: cand.kind)
        return VStack(spacing: 6) {
            if params.count > 1 {
                HStack(spacing: 5) {
                    ForEach(params) { p in
                        Button {
                            lockedParam = p
                        } label: {
                            Text(p.rawValue)
                                .font(.caption2.bold())
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 5)
                                .background(lockedParam == p ? Color.cyan : Color(.tertiarySystemFill))
                                .foregroundStyle(lockedParam == p ? .black : .primary)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
            }

            RulerScrubberView(
                label: lockedParam.rawValue,
                value: currentLockedValue(cand),
                unit: "mm",
                step: linearStepMM,
                stepOptions: [0.1, 0.5, 1.0, 5.0],
                accentColor: .cyan,
                onSelectStep: { linearStepMM = $0 },
                onDelta: { delta in applyLockedDelta(delta) },
                onTapValue: { openExactValueAlert(forLocked: lockedParam, current: cand) }
            )
        }
    }

    private func freeParamColor(_ p: CADFreeParam) -> Color {
        switch p {
        case .moveX, .rotX: return .red
        case .moveY, .rotY: return .green
        case .moveZ, .rotZ: return .blue
        }
    }

    private func freeXYZEditor(_ cand: CADPrimitive) -> some View {
        let planeRefs = primitives.filter { $0.kind == .plane }
        let isRot = freeParam.isRotation
        let activeColor = freeParamColor(freeParam)
        return VStack(spacing: 6) {
            HStack(spacing: 4) {
                ForEach(CADFreeParam.allCases) { p in
                    let pColor = freeParamColor(p)
                    let isActive = (freeParam == p)
                    Button {
                        freeParam = p
                    } label: {
                        Text(p.rawValue)
                            .font(.caption2.bold())
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .background(isActive ? pColor : pColor.opacity(0.18))
                            .foregroundStyle(isActive ? .white : pColor)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(pColor.opacity(isActive ? 1.0 : 0.6), lineWidth: 1))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                }
            }

            RulerScrubberView(
                label: isRot
                    ? "Xoay \(freeParam.rawValue) (\(useLocalFrame ? "Khối" : "Gốc"))"
                    : "Dịch \(freeParam.rawValue) (\(useLocalFrame ? "Khối" : "Gốc"))",
                value: currentFreeValue(),
                unit: isRot ? "°" : "mm",
                step: isRot ? angleStepDeg : linearStepMM,
                stepOptions: isRot ? [0.2, 1.0, 5.0] : [0.1, 0.5, 1.0, 5.0],
                accentColor: activeColor,
                onSelectStep: { s in
                    if isRot { angleStepDeg = s } else { linearStepMM = s }
                },
                onDelta: { delta in applyFreeDelta(delta) },
                onTapValue: { openExactValueAlertForFree() }
            )

            HStack(spacing: 6) {
                Button {
                    useLocalFrame.toggle()
                    freeMoveAccumMM = SIMD3<Float>()
                    freeRotAccumDeg = SIMD3<Float>()
                    rebuildOverlays()
                } label: {
                    Label(useLocalFrame ? "Hệ khối" : "Hệ gốc", systemImage: useLocalFrame ? "cube" : "globe")
                        .font(.caption2.bold())
                }
                .buttonStyle(.borderedProminent)
                .tint(useLocalFrame ? .blue : .orange)

                Button("Đổi trục 90°") {
                    guard let cur = candidatePreview else { return }
                    let flipped = CADMeshEditor.flipPrimitiveAxis90(cur)
                    updateCandidate(flipped)
                }
                .font(.caption2.bold())
                .buttonStyle(.bordered)

                Menu {
                    ForEach(CADAxisLock.allCases) { lock in
                        Button(lock.rawValue) {
                            axisLock = lock
                            applyConstraintToCandidate()
                        }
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
                                applyConstraintToCandidate()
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
                }
                Spacer()
            }
        }
    }

    private func scaleRefOptions(for kind: CADPrimitiveKind) -> [CADScaleRef] {
        switch kind {
        case .cylinder: return [.diameter, .length]
        case .sphere: return [.diameter]
        case .cone: return [.diameter, .diameter2, .length]
        case .plane: return [.parallelDist]
        }
    }

    private func currentScaleRefMM(_ cand: CADPrimitive) -> Float? {
        switch scaleRef {
        case .diameter: return cand.diameterMM
        case .diameter2: return cand.diameter2MM
        case .length: return cand.lengthMM
        case .parallelDist:
            guard let ref = primitives.first(where: { $0.id == refPlaneID && $0.kind == .plane })
                    ?? primitives.first(where: { $0.kind == .plane }) else { return nil }
            let n = simd_normalize(ref.axis)
            return abs(simd_dot(cand.origin - ref.origin, n)) * 1000.0
        }
    }

    private func realScaleEditor(_ cand: CADPrimitive) -> some View {
        let refs = scaleRefOptions(for: cand.kind)
        let curMM = currentScaleRefMM(cand)
        let targetMM = parseMM(scaleInputText)
        let factor: Float? = {
            guard let c = curMM, let t = targetMM, c > 0.2, t > 0.2 else { return nil }
            return t / c
        }()

        return VStack(spacing: 7) {
            if refs.count > 1 {
                HStack(spacing: 6) {
                    ForEach(refs) { r in
                        Button {
                            scaleRef = r
                        } label: {
                            Text(r.rawValue)
                                .font(.caption2.bold())
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 4)
                                .background(scaleRef == r ? Color.yellow : Color(.tertiarySystemFill))
                                .foregroundStyle(scaleRef == r ? .black : .primary)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(curMM != nil ? String(format: "Hiện tại: %.2f mm", curMM!) : "Chưa có mặt chuẩn")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    TextField("Nhập số đo thật (mm)", text: $scaleInputText)
                        .keyboardType(.decimalPad)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption.monospacedDigit())
                }
                Button("Xong") { dismissKeyboard() }
                    .font(.caption.bold())
                    .buttonStyle(.bordered)
            }

            if let f = factor {
                let pct = (f - 1.0) * 100.0
                Text(String(format: "Hệ số scale: %.3f× (%+.1f%%)", f, pct))
                    .font(.caption.bold().monospacedDigit())
                    .foregroundStyle(.yellow)
            } else {
                Text("Khung ôm sát mesh → nhập 1 số đo thật để tự tính tỉ lệ.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                Button("Scale toàn model") {
                    dismissKeyboard()
                    if let f = factor { applyGlobalScale(factor: f, pivot: cand.origin) }
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .disabled(factor == nil)
                .frame(maxWidth: .infinity)

                Button("Chỉ đổi cỡ khối") {
                    dismissKeyboard()
                    if let t = targetMM, t > 0.2 { applySingleBlockOverride(targetMM: t) }
                }
                .buttonStyle(.bordered)
                .disabled(targetMM == nil)
                .frame(maxWidth: .infinity)
            }
            .font(.caption.bold())
        }
    }

    // MARK: - Saved Primitives & Measurement Panel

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

                Menu("Công cụ") {
                    Button("Mặt cắt / DXF / PCD") { showSection = true }
                    Button("Mịn giữ cạnh") { applyFeatureSmooth() }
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

    // MARK: - Helpers & Parameter Math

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

    private func currentLockedValue(_ cand: CADPrimitive) -> Float {
        switch lockedParam {
        case .slideAxis: return lockedSlideAccumMM
        case .diameter: return cand.diameterMM
        case .diameter2: return cand.diameter2MM
        case .topEnd: return lockedTopAccumMM
        case .bottomEnd: return lockedBotAccumMM
        case .widthU: return cand.radius1 * 2000.0
        case .lengthV: return cand.radius2 * 2000.0
        }
    }

    private func currentFreeValue() -> Float {
        switch freeParam {
        case .moveX: return freeMoveAccumMM.x
        case .moveY: return freeMoveAccumMM.y
        case .moveZ: return freeMoveAccumMM.z
        case .rotX: return freeRotAccumDeg.x
        case .rotY: return freeRotAccumDeg.y
        case .rotZ: return freeRotAccumDeg.z
        }
    }

    private func applyLockedDelta(_ delta: Float) {
        guard let cur = candidatePreview else { return }
        var next = cur
        switch lockedParam {
        case .slideAxis:
            lockedSlideAccumMM += delta
            next = CADMeshEditor.transformPrimitive(cur, slideAxisMM: delta)
        case .diameter:
            next = CADMeshEditor.transformPrimitive(cur, radius1DeltaMM: delta * 0.5)
        case .diameter2:
            next = CADMeshEditor.transformPrimitive(cur, radius2DeltaMM: delta * 0.5)
        case .topEnd:
            lockedTopAccumMM += delta
            next = CADMeshEditor.transformPrimitive(cur, topEndDeltaMM: delta)
        case .bottomEnd:
            lockedBotAccumMM += delta
            next = CADMeshEditor.transformPrimitive(cur, bottomEndDeltaMM: delta)
        case .widthU:
            next = CADMeshEditor.transformPrimitive(cur, radius1DeltaMM: delta * 0.5)
        case .lengthV:
            next = CADMeshEditor.transformPrimitive(cur, radius2DeltaMM: delta * 0.5)
        }
        updateCandidate(next)
    }

    private func applyFreeDelta(_ delta: Float) {
        guard let cur = candidatePreview else { return }
        var dVec = SIMD3<Float>()
        var rVec = SIMD3<Float>()
        switch freeParam {
        case .moveX: freeMoveAccumMM.x += delta; dVec.x = delta
        case .moveY: freeMoveAccumMM.y += delta; dVec.y = delta
        case .moveZ: freeMoveAccumMM.z += delta; dVec.z = delta
        case .rotX: freeRotAccumDeg.x += delta; rVec.x = delta
        case .rotY: freeRotAccumDeg.y += delta; rVec.y = delta
        case .rotZ: freeRotAccumDeg.z += delta; rVec.z = delta
        }
        let next: CADPrimitive
        if useLocalFrame {
            next = CADMeshEditor.transformPrimitive(cur, localDeltaMM: dVec, localRotDeg: rVec)
        } else {
            next = CADMeshEditor.transformPrimitive(cur, worldDeltaMM: dVec, rotDeg: rVec)
        }
        updateCandidate(next)
    }

    private func openExactValueAlert(forLocked param: CADLockedParam, current: CADPrimitive) {
        exactValueTitle = "Nhập \(param.rawValue) (mm)"
        exactValueText = String(format: "%.2f", currentLockedValue(current))
        showExactValueAlert = true
    }

    private func openExactValueAlertForFree() {
        exactValueTitle = freeParam.isRotation ? "Nhập góc \(freeParam.rawValue) (°)" : "Nhập dịch \(freeParam.rawValue) (mm)"
        exactValueText = String(format: freeParam.isRotation ? "%.1f" : "%.2f", currentFreeValue())
        showExactValueAlert = true
    }

    private func applyExactValueFromAlert() {
        guard let v = parseMM(exactValueText), let cur = candidatePreview else { return }
        if editTab == .locked {
            let diff = v - currentLockedValue(cur)
            applyLockedDelta(diff)
        } else if editTab == .freeXYZ {
            let diff = v - currentFreeValue()
            applyFreeDelta(diff)
        }
    }

    private func updateCandidate(_ updated: CADPrimitive) {
        var refreshed = updated
        if !cachedFitSamplePts.isEmpty {
            refreshed.rmsMM = CADPrimitiveFitter.computeRMSMM(pts: cachedFitSamplePts, prim: updated)
        } else if selectedVertexCount >= 6 {
            refreshed = CADPrimitiveFitter.recomputeRMS(for: updated, mesh: currentMesh, mask: selectedMask)
        }
        candidatePreview = refreshed
        rebuildOverlays()
    }

    private func syncScalePlaceholder() {
        guard let cand = candidatePreview, let cur = currentScaleRefMM(cand) else { return }
        scaleInputText = String(format: "%.2f", cur)
    }

    private func applyConstraintToCandidate() {
        guard let cur = candidatePreview else { return }
        let refPlane = primitives.first(where: { $0.id == refPlaneID && $0.kind == .plane })
        let updated = CADPrimitiveFitter.applyManualOverrides(
            base: cur,
            mesh: currentMesh,
            mask: selectedMask,
            d1MM: nil,
            d2MM: nil,
            lengthMM: nil,
            planeOffsetMM: 0,
            axisLock: axisLock,
            planeRelation: planeRelation,
            refPlane: refPlane,
            parallelDistanceMM: nil
        )
        updateCandidate(updated)
    }

    private func applyGlobalScale(factor: Float, pivot: SIMD3<Float>) {
        pushUndo()
        let scaled = CADMeshEditor.scaleGlobalModel(
            mesh: currentMesh,
            primitives: primitives,
            candidate: candidatePreview,
            pivot: pivot,
            factor: factor
        )
        currentMesh = scaled.mesh
        primitives = scaled.primitives
        candidatePreview = scaled.candidate
        candidateBase = scaled.candidate
        hasModified = true

        let bounds = computeBoundsCenterAndEyeZ(currentMesh.vertices)
        centerScn = bounds.centerScn
        defaultEyeZ = bounds.eyeZ
        cachedFitSamplePts = selectedVertexCount >= 6
            ? CADPrimitiveFitter.extractSamples(mesh: currentMesh, mask: selectedMask, maxSamples: 1000).pts
            : []
        refreshMeshGeometry()
        rebuildOverlays()
        syncScalePlaceholder()
        statusText = String(format: "Đã scale toàn model %.3f× (%+.1f%%)", factor, (factor - 1.0) * 100.0)
    }

    private func applySingleBlockOverride(targetMM: Float) {
        guard let cur = candidatePreview else { return }
        var next = cur
        switch scaleRef {
        case .diameter:
            if cur.kind == .sphere || cur.kind == .cylinder {
                next = CADPrimitiveFitter.refitWithHeldDiameter(base: cur, mesh: currentMesh, mask: selectedMask, diameterMM: targetMM)
            } else if cur.kind == .cone {
                next.radius1 = max(0.001, targetMM / 2000.0)
            }
        case .diameter2:
            if cur.kind == .cone {
                next.radius2 = max(0.001, targetMM / 2000.0)
            }
        case .length:
            if cur.kind == .cylinder || cur.kind == .cone {
                next.length = max(0.003, targetMM / 1000.0)
            }
        case .parallelDist:
            if let ref = primitives.first(where: { $0.id == refPlaneID && $0.kind == .plane })
                ?? primitives.first(where: { $0.kind == .plane }) {
                next = CADPrimitiveFitter.applyManualOverrides(
                    base: cur,
                    mesh: currentMesh,
                    mask: selectedMask,
                    d1MM: nil, d2MM: nil, lengthMM: nil,
                    planeOffsetMM: 0,
                    axisLock: .free,
                    planeRelation: .parallel,
                    refPlane: ref,
                    parallelDistanceMM: targetMM
                )
            }
        }
        updateCandidate(next)
        statusText = String(format: "Đã chỉnh riêng %@ về %.2f mm", cur.name, targetMM)
    }

    // MARK: - Scene, Multi-Seed Fitting & Actions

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
            DispatchQueue.main.async { neighbors = adj }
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
            overlaysNode.addChildNode(CADOverlayBuilder.makePrimitiveOverlayNode(prim, centerScn: centerScn, isPreview: false, isSelected: isSel))
        }

        if let cand = candidatePreview {
            overlaysNode.addChildNode(CADOverlayBuilder.makePrimitiveOverlayNode(cand, centerScn: centerScn, isPreview: true, isSelected: false))
            if editTab == .freeXYZ {
                let arm = max(0.035, min(0.16, defaultEyeZ * 0.22))
                let xAx: SIMD3<Float>
                let yAx: SIMD3<Float>
                let zAx: SIMD3<Float>
                if useLocalFrame {
                    let w = simd_length(cand.axis) > 1e-6 ? simd_normalize(cand.axis) : SIMD3<Float>(0, 0, 1)
                    let uRaw = cand.uAxis - w * simd_dot(cand.uAxis, w)
                    let u = simd_length(uRaw) > 1e-4 ? simd_normalize(uRaw) : SIMD3<Float>(1, 0, 0)
                    let v = simd_normalize(simd_cross(w, u))
                    xAx = u; yAx = v; zAx = w
                } else {
                    xAx = SIMD3<Float>(1, 0, 0)
                    yAx = SIMD3<Float>(0, 1, 0)
                    zAx = SIMD3<Float>(0, 0, 1)
                }
                overlaysNode.addChildNode(CADOverlayBuilder.makeAxisGizmoNode(
                    at: cand.origin,
                    xAxis: xAx,
                    yAxis: yAx,
                    zAxis: zAx,
                    centerScn: centerScn,
                    armLength: arm
                ))
            } else if editTab == .locked && lockedParam == .slideAxis && cand.kind != .sphere {
                let arrowLen = max(0.06, cand.length * 1.45)
                overlaysNode.addChildNode(CADOverlayBuilder.makeSingleAxisArrowNode(
                    at: cand.origin,
                    axis: cand.axis,
                    length: arrowLen,
                    centerScn: centerScn,
                    color: .systemCyan
                ))
            }
        }

        if let meas = activeMeasurement,
           let s = meas.segmentStart,
           let e = meas.segmentEnd,
           let lineNode = CADOverlayBuilder.makeMeasurementLineNode(start: s, end: e, centerScn: centerScn) {
            overlaysNode.addChildNode(lineNode)
        }
    }

    private func clearSelection() {
        pickedSeeds.removeAll()
        selectedMask = [Bool](repeating: false, count: currentMesh.vertices.count)
        selectedVertexCount = 0
        candidateBase = nil
        candidatePreview = nil
        cachedFitSamplePts = []
        refreshMeshGeometry()
        rebuildOverlays()
        statusText = "Đã xóa vùng chọn"
    }

    private func handleSeedPick(_ worldPt: SCNVector3) {
        let hitOrig = meshFlip(SIMD3<Float>(worldPt.x, worldPt.y, worldPt.z) + centerScn)
        let meshCopy = currentMesh
        let adjCopy = neighbors
        let kind = activeShapeKind
        let existingSeeds = pickedSeeds
        isBusy = true
        statusText = "Đang nhận diện \(kind.rawValue)..."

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
            var seeds = existingSeeds
            if !seeds.contains(seed) { seeds.append(seed) }
            let result = CADPrimitiveFitter.fitFromSeeds(kind: kind, mesh: meshCopy, neighbors: adj, seeds: seeds)
            DispatchQueue.main.async {
                neighbors = adj
                isBusy = false
                guard let res = result else {
                    statusText = "Chưa fit được \(kind.rawValue) — thử chạm chỗ khác hoặc Khoanh tay"
                    return
                }
                pickedSeeds = seeds
                selectedMask = res.mask
                selectedVertexCount = res.mask.reduce(0) { $0 + ($1 ? 1 : 0) }
                presentCandidate(res.primitive, switchToOrbit: false)
                refreshMeshGeometry()
                statusText = String(format: "%@ • RMS %.2f mm • Chạm thêm mảnh rời hoặc kéo dải thước", res.primitive.name, res.primitive.rmsMM)
            }
        }
    }

    private func applyLassoFit() {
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
        guard count >= 10 else {
            statusText = "Vùng khoanh quá ít điểm — khoanh rộng hơn"
            return
        }
        pickedSeeds = []
        selectedMask = mask
        selectedVertexCount = count
        refreshMeshGeometry()
        runMaskFit(kind: activeShapeKind, mask: mask)
    }

    private func runSeedFit(kind: CADPrimitiveKind, seeds: [Int]) {
        let meshCopy = currentMesh
        let adjCopy = neighbors
        isBusy = true
        statusText = "Đang fit lại \(kind.rawValue)..."
        DispatchQueue.global(qos: .userInitiated).async {
            let adj = adjCopy.count == meshCopy.vertices.count ? adjCopy : CADRegionSelector.buildVertexNeighbors(meshCopy)
            let result = CADPrimitiveFitter.fitFromSeeds(kind: kind, mesh: meshCopy, neighbors: adj, seeds: seeds)
            DispatchQueue.main.async {
                neighbors = adj
                isBusy = false
                guard let res = result else {
                    statusText = "Không fit được \(kind.rawValue) từ vùng hiện tại"
                    return
                }
                selectedMask = res.mask
                selectedVertexCount = res.mask.reduce(0) { $0 + ($1 ? 1 : 0) }
                presentCandidate(res.primitive, switchToOrbit: false)
                refreshMeshGeometry()
            }
        }
    }

    private func runMaskFit(kind: CADPrimitiveKind, mask: [Bool]) {
        let meshCopy = currentMesh
        isBusy = true
        statusText = "Đang fit \(kind.rawValue) trên vùng khoanh..."
        DispatchQueue.global(qos: .userInitiated).async {
            let fitted: CADPrimitive?
            switch kind {
            case .plane: fitted = CADPrimitiveFitter.fitPlane(mesh: meshCopy, mask: mask)
            case .cylinder: fitted = CADPrimitiveFitter.fitCylinder(mesh: meshCopy, mask: mask)
            case .sphere: fitted = CADPrimitiveFitter.fitSphere(mesh: meshCopy, mask: mask)
            case .cone: fitted = CADPrimitiveFitter.fitCone(mesh: meshCopy, mask: mask)
            }
            DispatchQueue.main.async {
                isBusy = false
                guard let prim = fitted else {
                    statusText = "Vùng khoanh chưa đủ rõ để fit \(kind.rawValue)"
                    return
                }
                presentCandidate(prim, switchToOrbit: true)
            }
        }
    }

    private func presentCandidate(_ rawPrim: CADPrimitive, switchToOrbit: Bool) {
        var prim = rawPrim
        let nextIdx = primitives.filter { $0.kind == prim.kind }.count + 1
        prim.name = "\(prim.kind.defaultPrefix) \(nextIdx)"

        candidateBase = prim
        candidatePreview = prim
        lockedSlideAccumMM = 0
        lockedTopAccumMM = 0
        lockedBotAccumMM = 0
        freeMoveAccumMM = SIMD3<Float>()
        freeRotAccumDeg = SIMD3<Float>()
        axisLock = .free
        planeRelation = .none
        refPlaneID = primitives.first(where: { $0.kind == .plane })?.id

        editTab = .locked
        lockedParam = (prim.kind == .sphere) ? .diameter : .slideAxis
        freeParam = .moveZ
        useLocalFrame = true
        scaleRef = (prim.kind == .plane) ? .parallelDist : .diameter
        cachedFitSamplePts = selectedVertexCount >= 6
            ? CADPrimitiveFitter.extractSamples(mesh: currentMesh, mask: selectedMask, maxSamples: 1000).pts
            : []
        syncScalePlaceholder()
        if switchToOrbit { interactMode = .orbit }
        rebuildOverlays()
    }

    private func cancelCandidate() {
        candidateBase = nil
        candidatePreview = nil
        pickedSeeds = []
        selectedMask = [Bool](repeating: false, count: currentMesh.vertices.count)
        selectedVertexCount = 0
        cachedFitSamplePts = []
        refreshMeshGeometry()
        rebuildOverlays()
        statusText = "Đã hủy bản nháp"
    }

    private func commitCandidate(snapToMesh: Bool) {
        guard let finalPrim = candidatePreview else { return }
        pushUndo()
        primitives.append(finalPrim)
        selectedPrimitiveIDs = [finalPrim.id]
        hasModified = true

        if !snapToMesh {
            candidateBase = nil
            candidatePreview = nil
            pickedSeeds = []
            selectedMask = [Bool](repeating: false, count: currentMesh.vertices.count)
            selectedVertexCount = 0
            cachedFitSamplePts = []
            refreshMeshGeometry()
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
            let adj = adjCopy.count == meshCopy.vertices.count ? adjCopy : CADRegionSelector.buildVertexNeighbors(meshCopy)
            let snapped = CADMeshEditor.snapMesh(mesh: meshCopy, mask: maskCopy, neighbors: adj, to: finalPrim, featherRings: 2)
            DispatchQueue.main.async {
                neighbors = adj
                currentMesh = snapped
                candidateBase = nil
                candidatePreview = nil
                pickedSeeds = []
                selectedMask = [Bool](repeating: false, count: snapped.vertices.count)
                selectedVertexCount = 0
                cachedFitSamplePts = []
                isBusy = false
                refreshMeshGeometry()
                rebuildOverlays()
                statusText = "Đã ép \(finalPrim.name) chuẩn vào lưới"
            }
        }
    }

    // MARK: - List, Align, Smooth, Undo/Redo, Save & STEP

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
        let result = CADMeshEditor.alignWorld(mesh: currentMesh, primitives: primitives, basePlane: basePlane, secondary: sec)
        currentMesh = result.0
        primitives = result.1
        candidateBase = nil
        candidatePreview = nil
        pickedSeeds = []
        selectedMask = [Bool](repeating: false, count: currentMesh.vertices.count)
        selectedVertexCount = 0
        cachedFitSamplePts = []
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
            let adj = adjCopy.count == meshCopy.vertices.count ? adjCopy : CADRegionSelector.buildVertexNeighbors(meshCopy)
            let smoothed = CADMeshEditor.featurePreservingSmooth(mesh: meshCopy, neighbors: adj, iterations: 2, sharpnessDeg: 28.0)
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

    private func pushUndo() {
        undoStack.append(CADUndoSnapshot(mesh: currentMesh, primitives: primitives))
        if undoStack.count > 10 { undoStack.removeFirst() }
        redoStack.removeAll()
    }

    private func restoreSnapshot(_ snap: CADUndoSnapshot) {
        currentMesh = snap.mesh
        primitives = snap.primitives
        selectedPrimitiveIDs.removeAll { id in !primitives.contains(where: { $0.id == id }) }
        pickedSeeds = []
        selectedMask = [Bool](repeating: false, count: currentMesh.vertices.count)
        selectedVertexCount = 0
        candidateBase = nil
        candidatePreview = nil
        let bounds = computeBoundsCenterAndEyeZ(currentMesh.vertices)
        centerScn = bounds.centerScn
        defaultEyeZ = bounds.eyeZ
        refreshMeshGeometry()
        rebuildOverlays()
    }

    private func performUndo() {
        guard let snap = undoStack.popLast() else { return }
        redoStack.append(CADUndoSnapshot(mesh: currentMesh, primitives: primitives))
        if redoStack.count > 10 { redoStack.removeFirst() }
        restoreSnapshot(snap)
        statusText = "Đã hoàn tác"
    }

    private func performRedo() {
        guard let snap = redoStack.popLast() else { return }
        undoStack.append(CADUndoSnapshot(mesh: currentMesh, primitives: primitives))
        if undoStack.count > 10 { undoStack.removeFirst() }
        restoreSnapshot(snap)
        statusText = "Đã làm lại"
    }

    private var projectMesh: MeshData {
        var copy = currentMesh
        copy.primitives = primitives
        return copy
    }

    private func saveOverwrite() {
        isBusy = true
        store.updateScan(id: record.id, mesh: projectMesh) { updated in
            isBusy = false
            guard let updated else { statusText = "Lỗi lưu CAD • Kiểm tra bộ nhớ"; return }
            onSaved(updated)
        }
    }

    private func saveAsCopy() {
        isBusy = true
        store.saveScan(mesh: projectMesh, modeSummary: record.modeSummary, customName: "\(record.name) (CAD)") { created in
            isBusy = false
            guard let created else { statusText = "Lỗi lưu CAD • Kiểm tra bộ nhớ"; return }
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
