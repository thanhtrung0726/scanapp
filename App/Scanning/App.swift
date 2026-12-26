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

enum ScanScaleMode: String, CaseIterable {
    case detail = "0.8 mm"
    case small = "Nhỏ 1.0"
    case medium = "Vừa 1.35"
    case large = "Lớn 1.8"

    var voxelSize: Float {
        switch self {
        case .detail: return 0.0008
        case .small: return 0.0010
        case .medium: return 0.00135
        case .large: return 0.0018
        }
    }

    var truncFront: Float {
        switch self {
        case .detail: return 0.0038
        case .small: return 0.0045
        case .medium: return 0.0060
        case .large: return 0.0075
        }
    }

    var truncBack: Float {
        switch self {
        case .detail: return 0.0020
        case .small: return 0.0024
        case .medium: return 0.0032
        case .large: return 0.0040
        }
    }

    var maxDepthMM: Float {
        switch self {
        case .detail: return 400
        case .small: return 600
        case .medium: return 800
        case .large: return 1000
        }
    }

    var sampleStride: Int {
        switch self {
        case .detail: return 1
        case .small, .medium: return 2
        case .large: return 3
        }
    }

    var shortLabel: String {
        switch self {
        case .detail: return "Chi tiết • voxel 0.8mm"
        case .small: return "Nhỏ 1.0mm"
        case .medium: return "Vừa 1.35mm"
        case .large: return "Lớn 1.8mm"
        }
    }
}

enum AppScreen {
    case home
    case scan
    case local
}

struct HomeView: View {
    let savedCount: Int
    let onScan: () -> Void
    let onLocal: () -> Void

    var body: some View {
        VStack(spacing: 28) {
            Spacer()

            VStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 24)
                        .fill(
                            LinearGradient(
                                colors: [Color.green.opacity(0.85), Color.teal.opacity(0.85)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 84, height: 84)
                    Image(systemName: "cube.transparent.fill")
                        .font(.system(size: 42))
                        .foregroundStyle(.white)
                }
                Text("Scan3D")
                    .font(.largeTitle.bold())
                Text("TrueDepth 3D Scanner")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 14) {
                Button(action: onScan) {
                    HStack(spacing: 16) {
                        ZStack {
                            Circle()
                                .fill(Color.white.opacity(0.22))
                                .frame(width: 52, height: 52)
                            Image(systemName: "camera.viewfinder")
                                .font(.title2.weight(.semibold))
                                .foregroundStyle(.white)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Scan")
                                .font(.title3.bold())
                                .foregroundStyle(.white)
                            Text("Mở camera TrueDepth để quét vật thể 3D")
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.85))
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.9))
                    }
                    .padding(18)
                    .background(
                        LinearGradient(
                            colors: [Color.green, Color(red: 0.12, green: 0.62, blue: 0.42)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 18))
                }
                .buttonStyle(.plain)

                Button(action: onLocal) {
                    HStack(spacing: 16) {
                        ZStack {
                            Circle()
                                .fill(Color.blue.opacity(0.15))
                                .frame(width: 52, height: 52)
                            Image(systemName: "folder.fill")
                                .font(.title2.weight(.semibold))
                                .foregroundStyle(.blue)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                Text("Local")
                                    .font(.title3.bold())
                                    .foregroundStyle(.primary)
                                if savedCount > 0 {
                                    Text("\(savedCount)")
                                        .font(.caption.bold().monospacedDigit())
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 2)
                                        .background(Color.blue.opacity(0.16))
                                        .foregroundStyle(.blue)
                                        .clipShape(Capsule())
                                }
                            }
                            Text("Xem lại, đổi tên, xuất file & chia sẻ mô hình đã lưu")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(18)
                    .background(Color(.secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 18))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 20)

            Spacer()
        }
        .background(Color(.systemBackground))
    }
}

struct ContentView: View {
    @StateObject private var s = Scanner()
    @ObservedObject private var library = ScanLibraryStore.shared
    @State private var screen: AppScreen = .home
    @State private var confirmDelete = false
    @State private var showOptions = false
    @State private var qualitySettings = false

    var body: some View {
        Group {
            switch screen {
            case .home:
                HomeView(
                    savedCount: library.records.count,
                    onScan: { screen = .scan },
                    onLocal: { screen = .local }
                )

            case .local:
                LocalLibraryView(
                    store: library,
                    onGoHome: { screen = .home },
                    onGoScan: { screen = .scan }
                )

            case .scan:
                scannerView
            }
        }
        .onChange(of: screen) { next in
            UIApplication.shared.isIdleTimerDisabled = (next == .scan)
            if next == .scan {
                s.enterScanner()
            } else {
                s.leaveScanner()
            }
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = (screen == .scan)
            if screen == .scan {
                s.enterScanner()
            }
        }
    }

    private var scannerView: some View {
        VStack(spacing: 8) {
            if s.phase == .idle || s.phase == .finished {
                scannerTopBar
            }

            scannerViewport
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()

            statusBadgeView

            switch s.phase {
            case .idle:
                idleControls
            case .scanning:
                if !s.isMarkerPreScan {
                HStack {
                    if s.hasMetal {
                        Button(s.coverage ? "Độ phủ" : "Bề mặt") { s.toggleCoverage() }
                            .buttonStyle(.bordered)
                        if s.coverage { Text("🔴 Thiếu  🟡 Ít  🟢 Dày") }
                    }
                    Spacer()
                    Text(s.liveQuality)
                }
                .font(.caption2.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.68)
                .padding(.horizontal)
            }
            scanningControls
            case .finished:
                finishedControls
            }
        }
        .padding(.bottom, 8)
        .sheet(isPresented: $qualitySettings) { QualitySettings(scanner: s) }
        .sheet(item: $s.shareItem) { item in
            ActivityShareSheet(url: item.url)
        }
        .onChange(of: s.depth) { v in s.setDepth(v) }
        .onChange(of: s.scanROI) { r in s.setROI(r) }
        .onChange(of: s.objectMode) { m in s.setIdleObjectMode(m) }
        .onChange(of: s.markerMode) { m in s.setIdleMarkerMode(m) }
        .onChange(of: s.mirror45) { m in s.setMirror45(m) }
        .onChange(of: s.scaleMode) { sc in
            if s.depth > sc.maxDepthMM { s.depth = sc.maxDepthMM }
            s.setIdleScaleMode(sc)
        }
        .alert("Xóa bản quét này?", isPresented: $confirmDelete) {
            Button("Xóa", role: .destructive) { s.deleteCurrentAndReset() }
            Button("Không", role: .cancel) {}
        } message: {
            Text("Dữ liệu vừa quét sẽ bị xóa khỏi Local để quét lại từ đầu.")
        }
    }

    private var scannerTopBar: some View {
        HStack {
            Button {
                screen = .home
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.body.weight(.semibold))
                    Text("Home")
                }
            }
            Spacer()
            Text(s.phase == .idle ? "Quét 3D" : (s.currentSavedRecordName ?? "Kết quả quét"))
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            Spacer()
            Button {
                screen = .local
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "folder")
                    if library.records.count > 0 {
                        Text("\(library.records.count)")
                            .font(.caption.monospacedDigit())
                    }
                }
            }
            .accessibilityLabel("Local")
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
    }

    private var scannerViewport: some View {
        ZStack {
            Color.black
            if s.phase == .finished {
                SceneView(scene: s.scene, pointOfView: s.inspectEye, options: [.allowsCameraControl])
            } else {
                ZStack {
                    CameraPreviewView(
                        session: s.session,
                        onVolumeUp: { s.volumeUpPressed() },
                        onVolumeDown: { s.volumeDownPressed() }
                    )
                    .scaleEffect(x: s.mirror45 ? -1 : 1, y: 1)

                    if s.phase == .scanning, let liveImg = s.liveOverlayImage {
                        Image(uiImage: liveImg)
                            .resizable()
                            .scaleEffect(x: s.mirror45 ? -1 : 1, y: 1)
                    }
                    ScanCanvasOverlayView(
                        previewPoints: s.previewDots,
                        previewIsStandby: s.phase == .scanning && !s.isRecording,
                        yellowMarkers: s.yellowDots,
                        memorizedRedPoints: s.memorizedRedDots,
                        redDots: s.detectedOverlayMarkers
                    )
                    CropOverlayView(roi: $s.scanROI, editable: s.phase == .idle)
                }
                .aspectRatio(3.0 / 4.0, contentMode: .fit)
            }
        }
    }

    private var statusBadgeColor: Color {
        guard s.phase == .scanning else { return Color.clear }
        if s.isMarkerPreScan { return Color.purple.opacity(0.88) }
        if s.isRecording { return Color.green.opacity(0.85) }
        if !s.hasStartedFirstShot { return Color.blue.opacity(0.85) }
        return s.isTrackingLocked ? Color.green.opacity(0.80) : Color.orange.opacity(0.90)
    }

    private var statusBadgeView: some View {
        Text(s.status)
            .font(.caption.weight(s.phase == .scanning ? .semibold : .regular))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .padding(.horizontal, 12)
            .padding(.vertical, s.phase == .scanning ? 4 : 0)
            .foregroundStyle(s.phase == .scanning ? .white : .primary)
            .background(statusBadgeColor)
            .clipShape(Capsule())
    }

    private var idleControls: some View {
        VStack(spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    showOptions.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Text("\(s.objectMode.rawValue) • \(s.markerMode.rawValue) • \(s.scaleMode.shortLabel)\(s.mirror45 ? " • Gương 45°" : "")")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Spacer()
                    Image(systemName: showOptions ? "chevron.down" : "chevron.up")
                        .font(.caption2.weight(.semibold))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)
            .padding(.horizontal)

            if showOptions {
                idleOptionsDrawer
            }

            HStack(spacing: 10) {
                Text("\(Int(s.depth)) mm")
                    .font(.caption.monospacedDigit())
                    .frame(width: 56, alignment: .leading)
                Slider(value: $s.depth, in: 160...s.scaleMode.maxDepthMM)
                Button("Bắt đầu (+)") {
                    showOptions = false
                    s.startScan()
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal)
        }
    }

    private var idleOptionsDrawer: some View {
        VStack(spacing: 6) {
            Picker("Chế độ vật", selection: $s.objectMode) {
                ForEach(ScanObjectMode.allCases, id: \.self) { m in Text(m.rawValue).tag(m) }
            }
            .pickerStyle(.segmented)

            Picker("Chế độ bám", selection: $s.markerMode) {
                ForEach(ScanMarkerMode.allCases, id: \.self) { m in Text(m.rawValue).tag(m) }
            }
            .pickerStyle(.segmented)

            Picker("Kích thước", selection: $s.scaleMode) {
                ForEach(ScanScaleMode.allCases, id: \.self) { m in Text(m.rawValue).tag(m) }
            }
            .pickerStyle(.segmented)

            Toggle("Gương 45° (Lật ngang + Gyro)", isOn: $s.mirror45)
                .font(.caption)

            if s.markerMode == .marker {
                Toggle("Quét khung Marker trước (Khóa cứng)", isOn: $s.preScanMarkers)
                    .font(.caption)
            }

            if s.scaleMode == .detail {
                Text("Lỗ sâu • Quét hai phía, giữ một vùng chung để ghép. Không vá miệng lỗ cần đo.")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
            Button {
                qualitySettings = true
            } label: {
                Label(String(format: "Chất lượng & hiệu chuẩn  ×%.5f", s.applyScale ? s.savedScale : 1),
                      systemImage: "slider.horizontal.3")
            }.font(.caption.bold()).buttonStyle(.bordered)
            Text(s.modeDescription)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal)
    }

    private var scanningControls: some View {
        Group {
            if s.isMarkerPreScan {
                HStack(spacing: 12) {
                    Button("Khóa khung (\(s.lockedPhysicalMarkerCount) mốc) (-)") {
                        s.lockMarkerFramework()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .controlSize(.large)
                    .disabled(s.lockedPhysicalMarkerCount < (s.usesStaticRings ? MarkerResumeGate.minimum : 3) || (s.usesStaticRings && !s.isTrackingLocked))

                    Button("Hủy (+)") { s.reset() }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .controlSize(.large)
                }
                .padding(.horizontal)
            } else {
                let shootTint: Color = s.isRecording
                    ? .orange
                    : (!s.hasStartedFirstShot ? .blue : (s.isTrackingLocked ? .green : .orange))
                HStack(spacing: 12) {
                    let waiting = s.usesStaticRings && !s.isRecording && !s.isTrackingLocked
                    let startTitle = s.usesStaticRings && s.hasStartedFirstShot ? "Tiếp tục (-)" : "Bắn tia (-)"
                    Button(s.isRecording ? "Tạm dừng (-)" : (waiting ? "Chờ mốc" : startTitle)) {
                        s.toggleRecording()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(waiting)
                    .tint(shootTint)
                    .controlSize(.large)

                    Button("Hoàn tất (+)") { s.stopScan() }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .controlSize(.large)
                }
                .padding(.horizontal)
            }
        }
    }

    private var finishedControls: some View {
        Group {
            HStack(spacing: 12) {
                Menu("Xuất file") {
                    ForEach(Format.allCases, id: \.self) { f in
                        Button(f.rawValue) { s.export(f) }
                    }
                }
                .buttonStyle(.borderedProminent)

                Button("Quét mới") { s.reset() }
                    .buttonStyle(.bordered)

                Button("Xóa", role: .destructive) { confirmDelete = true }
                    .buttonStyle(.bordered)
            }
            if !s.qualityReport.isEmpty {
                ShareLink("Chia sẻ báo cáo quét", item: s.qualityReport).font(.caption)
            }
            if let url = s.file {
                ShareLink("Gửi \(url.lastPathComponent)", item: url)
                    .font(.caption)
            }
        }
    }
}

final class LegacyVolumeButtonHandler: NSObject {
    private var obs: NSKeyValueObservation?
    private weak var volumeView: MPVolumeView?
    private var ignoringNext = false
    private var lastTrigger: TimeInterval = 0
    private var lastVolume: Float = 0.5
    private let onVolumeUp: () -> Void
    private let onVolumeDown: () -> Void

    init(host: UIView, onVolumeUp: @escaping () -> Void, onVolumeDown: @escaping () -> Void) {
        self.onVolumeUp = onVolumeUp
        self.onVolumeDown = onVolumeDown
        super.init()

        let audio = AVAudioSession.sharedInstance()
        try? audio.setCategory(.ambient, options: .mixWithOthers)
        try? audio.setActive(true)
        lastVolume = audio.outputVolume

        let mv = MPVolumeView(frame: CGRect(x: -2000, y: -2000, width: 1, height: 1))
        mv.alpha = 0.01
        mv.isUserInteractionEnabled = false
        host.addSubview(mv)
        volumeView = mv

        obs = audio.observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            guard let self, let vol = change.newValue else { return }
            if self.ignoringNext {
                self.ignoringNext = false
                self.lastVolume = vol
                return
            }
            let prev = self.lastVolume
            self.lastVolume = vol
            let now = CACurrentMediaTime()
            if now - self.lastTrigger > 0.35 {
                if vol > prev + 0.005 {
                    self.lastTrigger = now
                    DispatchQueue.main.async { self.onVolumeUp() }
                } else if vol < prev - 0.005 {
                    self.lastTrigger = now
                    DispatchQueue.main.async { self.onVolumeDown() }
                }
            }
            if vol <= 0.08 || vol >= 0.92 {
                DispatchQueue.main.async {
                    if let slider = self.volumeView?.subviews.compactMap({ $0 as? UISlider }).first {
                        self.ignoringNext = true
                        self.lastVolume = 0.5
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
    var onVolumeUp: (() -> Void)?
    var onVolumeDown: (() -> Void)?

    private var captureInteraction: AnyObject?
    private var legacyHandler: LegacyVolumeButtonHandler?
    private var lastTriggerUp: TimeInterval = 0
    private var lastTriggerDown: TimeInterval = 0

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
                    if event.phase == .ended { self?.fireVolumeDown() }
                },
                secondary: { [weak self] event in
                    if event.phase == .ended { self?.fireVolumeUp() }
                }
            )
            inter.isEnabled = true
            addInteraction(inter)
            captureInteraction = inter
        } else {
            legacyHandler = LegacyVolumeButtonHandler(
                host: self,
                onVolumeUp: { [weak self] in self?.fireVolumeUp() },
                onVolumeDown: { [weak self] in self?.fireVolumeDown() }
            )
        }
    }

    private func fireVolumeUp() {
        let now = CACurrentMediaTime()
        guard now - lastTriggerUp > 0.35 else { return }
        lastTriggerUp = now
        DispatchQueue.main.async { [weak self] in
            self?.onVolumeUp?()
        }
    }

    private func fireVolumeDown() {
        let now = CACurrentMediaTime()
        guard now - lastTriggerDown > 0.28 else { return }
        lastTriggerDown = now
        DispatchQueue.main.async { [weak self] in
            self?.onVolumeDown?()
        }
    }
}

struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession
    let onVolumeUp: () -> Void
    let onVolumeDown: () -> Void

    func makeUIView(context: Context) -> PreviewHostView {
        let v = PreviewHostView()
        v.previewLayer.session = session
        v.previewLayer.videoGravity = .resizeAspect
        v.onVolumeUp = onVolumeUp
        v.onVolumeDown = onVolumeDown
        return v
    }

    func updateUIView(_ v: PreviewHostView, context: Context) {
        if v.previewLayer.session !== session {
            v.previewLayer.session = session
        }
        v.onVolumeUp = onVolumeUp
        v.onVolumeDown = onVolumeDown
    }
}

struct ScanCanvasOverlayView: View {
    let previewPoints: [SIMD2<Float>]
    let previewIsStandby: Bool
    let yellowMarkers: [SIMD2<Float>]
    let memorizedRedPoints: [SIMD2<Float>]
    let redDots: [OverlayMarkerDot]

    var body: some View {
        Canvas { context, size in
            let w = size.width
            let h = size.height
            let minSide = min(w, h)

            if !previewPoints.isEmpty {
                let ptColor = previewIsStandby
                    ? Color(red: 0.15, green: 0.90, blue: 0.95, opacity: 0.85)
                    : Color(red: 0.22, green: 0.85, blue: 0.45, opacity: 0.85)
                var pPath = Path()
                for p in previewPoints {
                    pPath.addRect(CGRect(x: CGFloat(p.x) * w - 1.2, y: CGFloat(p.y) * h - 1.2, width: 2.4, height: 2.4))
                }
                context.fill(pPath, with: .color(ptColor))
            }

            if !yellowMarkers.isEmpty {
                var yPath = Path()
                for p in yellowMarkers {
                    yPath.addEllipse(in: CGRect(x: CGFloat(p.x) * w - 3.5, y: CGFloat(p.y) * h - 3.5, width: 7.0, height: 7.0))
                }
                context.fill(yPath, with: .color(Color.yellow))
                context.stroke(yPath, with: .color(Color.black.opacity(0.65)), lineWidth: 1.0)
            }

            if !memorizedRedPoints.isEmpty {
                var rPath = Path()
                for p in memorizedRedPoints {
                    rPath.addEllipse(in: CGRect(x: CGFloat(p.x) * w - 3.0, y: CGFloat(p.y) * h - 3.0, width: 6.0, height: 6.0))
                }
                context.fill(rPath, with: .color(Color.gray.opacity(0.55)))
                context.stroke(rPath, with: .color(Color.white.opacity(0.6)), lineWidth: 0.8)
            }

            for dot in redDots {
                let cx = dot.x * w
                let cy = dot.y * h
                let r = max(7.0, dot.radius * minSide * 1.35)

                let ringRect = CGRect(x: cx - r, y: cy - r, width: r * 2.0, height: r * 2.0)
                let ringPath = Path(ellipseIn: ringRect)
                context.stroke(ringPath, with: .color(Color.white.opacity(0.65)), lineWidth: 3.4)
                context.stroke(ringPath, with: .color(Color.red), lineWidth: dot.confirmed ? 2.2 : 1.7)

                let centerRect = CGRect(x: cx - 3.0, y: cy - 3.0, width: 6.0, height: 6.0)
                context.fill(Path(ellipseIn: centerRect), with: .color(Color.red))

                if dot.id > 0 && dot.confirmed {
                    let label = Text("#\(dot.id)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(.red)
                    context.draw(label, at: CGPoint(x: cx, y: max(8.0, cy - r - 8.0)))
                }
            }
        }
        .allowsHitTesting(false)
    }
}

struct CropOverlayView: View {
    @Binding var roi: CGRect
    let editable: Bool

    @State private var dragStartROI: CGRect?
    private static let defaultROI = CGRect(x: 0.15, y: 0.18, width: 0.70, height: 0.64)
    private let minSide: CGFloat = 0.22
    private let edgeMargin: CGFloat = 0.04

    var body: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let h = max(1, geo.size.height)
            let pxRect = CGRect(
                x: roi.minX * w,
                y: roi.minY * h,
                width: roi.width * w,
                height: roi.height * h
            )

            ZStack(alignment: .topLeading) {
                Path { path in
                    path.addRect(CGRect(origin: .zero, size: geo.size))
                    path.addRect(pxRect)
                }
                .fill(Color.black.opacity(editable ? 0.45 : 0.22), style: FillStyle(eoFill: true))
                .allowsHitTesting(false)

                Rectangle()
                    .strokeBorder(Color.green.opacity(editable ? 0.95 : 0.70), lineWidth: editable ? 2 : 1.5)
                    .frame(width: pxRect.width, height: pxRect.height)
                    .position(x: pxRect.midX, y: pxRect.midY)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 2)
                            .onChanged { val in
                                guard editable else { return }
                                let base = dragStartROI ?? roi
                                if dragStartROI == nil { dragStartROI = base }
                                let dx = val.translation.width / w
                                let dy = val.translation.height / h
                                let nx = min(1.0 - edgeMargin - base.width, max(edgeMargin, base.minX + dx))
                                let ny = min(1.0 - edgeMargin - base.height, max(edgeMargin, base.minY + dy))
                                roi = CGRect(x: nx, y: ny, width: base.width, height: base.height)
                            }
                            .onEnded { _ in dragStartROI = nil }
                    )

                if editable {
                    cornerHandle(x: pxRect.minX, y: pxRect.minY, moveLeft: true, moveTop: true, w: w, h: h)
                    cornerHandle(x: pxRect.maxX, y: pxRect.minY, moveLeft: false, moveTop: true, w: w, h: h)
                    cornerHandle(x: pxRect.minX, y: pxRect.maxY, moveLeft: true, moveTop: false, w: w, h: h)
                    cornerHandle(x: pxRect.maxX, y: pxRect.maxY, moveLeft: false, moveTop: false, w: w, h: h)

                    HStack(spacing: 8) {
                        Text("Kéo khung hoặc 4 góc để crop")
                            .font(.caption2)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.black.opacity(0.6))
                            .clipShape(Capsule())
                        if abs(roi.minX - Self.defaultROI.minX) > 0.01 ||
                           abs(roi.minY - Self.defaultROI.minY) > 0.01 ||
                           abs(roi.width - Self.defaultROI.width) > 0.01 ||
                           abs(roi.height - Self.defaultROI.height) > 0.01 {
                            Button("Đặt lại") { roi = Self.defaultROI }
                                .font(.caption2.bold())
                                .foregroundStyle(.green)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.black.opacity(0.7))
                                .clipShape(Capsule())
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 8)
                }
            }
        }
        .allowsHitTesting(editable)
    }

    private func cornerHandle(x: CGFloat, y: CGFloat, moveLeft: Bool, moveTop: Bool, w: CGFloat, h: CGFloat) -> some View {
        Circle()
            .fill(Color.green)
            .overlay(Circle().stroke(Color.white, lineWidth: 2))
            .frame(width: 14, height: 14)
            .frame(width: 30, height: 30)
            .contentShape(Rectangle())
            .position(x: x, y: y)
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { val in
                        guard editable else { return }
                        let base = dragStartROI ?? roi
                        if dragStartROI == nil { dragStartROI = base }
                        let dx = val.translation.width / w
                        let dy = val.translation.height / h

                        var left = base.minX
                        var right = base.maxX
                        var top = base.minY
                        var bottom = base.maxY

                        if moveLeft {
                            left = min(right - minSide, max(edgeMargin, base.minX + dx))
                        } else {
                            right = max(left + minSide, min(1.0 - edgeMargin, base.maxX + dx))
                        }
                        if moveTop {
                            top = min(bottom - minSide, max(edgeMargin, base.minY + dy))
                        } else {
                            bottom = max(top + minSide, min(1.0 - edgeMargin, base.maxY + dy))
                        }
                        roi = CGRect(x: left, y: top, width: right - left, height: bottom - top)
                    }
                    .onEnded { _ in dragStartROI = nil }
            )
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

struct Sample { var p: SIMD3<Float>; var n: SIMD3<Float> }

final class Scanner: NSObject, ObservableObject, AVCaptureDataOutputSynchronizerDelegate {
    @Published var coverage = true
    @Published var protectEdges = true
    @Published var enableLoop = true
    @Published var applyScale = !UserDefaults.standard.bool(forKey: "scan.scale.disabled") {
        didSet { UserDefaults.standard.set(!applyScale, forKey: "scan.scale.disabled") }
    }
    @Published var liveQuality = ""
    @Published var qualityReport = ""
    var hasMetal: Bool { gpuMesher != nil }
    private var calibrationKey: String {
        "scan.depth.scale.v1.\(Int((scaleMode.voxelSize*1_000_000).rounded())).\(mirror45)"
    }
    var savedScale: Float {
        let value = UserDefaults.standard.float(forKey: calibrationKey)
        return (0.95...1.05).contains(value) ? value : 1
    }
    func setScale(_ factor: Float) {
        UserDefaults.standard.set(factor, forKey: calibrationKey)
        applyScale = true
    }
    func toggleCoverage() {
        coverage.toggle()
        liveOverlayImage = nil
        let enabled = coverage
        queue.async { self.gpuMesher?.showCoverage = enabled }
    }
    private let workspace = DepthWorkspace()
    private var activeScale: Float = 1
    private var activeLoop = true
    private var orbit = ScanOrbit()
    private var anchor = [Sample]()
    private var pivot = SIMD3<Float>.zero
    private var fpsTime: Double = 0
    private var fpsFrames = 0
    private var fps = 0
    private var dropouts = 0
    private var wasLost = false
    private var qualityFrames = 0
    private var integratedFrames = 0

    @Published var depth: Float = 450
    @Published var phase: ScanPhase = .idle
    @Published var objectMode: ScanObjectMode = .staticModel
    @Published var markerMode: ScanMarkerMode = .noMarker
    @Published var scaleMode: ScanScaleMode = .small
    @Published var mirror45 = false
    @Published var preScanMarkers = true
    @Published var isMarkerPreScan = false
    @Published var isMarkerMapLocked = false
    @Published var lockedPhysicalMarkerCount = 0
    @Published var isRecording = false
    var usesStaticRings: Bool { objectMode == .staticModel && markerMode == .marker }
    @Published var isTrackingLocked = false
    @Published var hasStartedFirstShot = false
    @Published var status = "Đang mở camera..."
    @Published var file: URL?
    @Published var shareItem: ExportedShareItem?
    @Published var currentSavedRecordName: String?
    @Published var liveOverlayImage: UIImage?
    @Published var previewDots: [SIMD2<Float>] = []
    @Published var yellowDots: [SIMD2<Float>] = []
    @Published var memorizedRedDots: [SIMD2<Float>] = []
    @Published var detectedOverlayMarkers: [OverlayMarkerDot] = []
    @Published var scanROI = CGRect(x: 0.15, y: 0.18, width: 0.70, height: 0.64)

    var isCurrentModeReady: Bool { true }

    var modeDescription: String {
        switch (objectMode, markerMode) {
        case (.staticModel, .noMarker):
            return "Cầm tay • Chỉ mốc vàng tự động (tắt tìm chấm đỏ cho nhẹ máy)"
        case (.staticModel, .marker):
            return "Vòng đỏ đang thấy • Chấm xám đã nhớ • Cần 4 mốc"
        case (.turntable, .noMarker):
            return "Bàn xoay (tắt IMU) • Tự bám bề mặt & chấm đỏ quanh bàn"
        case (.turntable, .marker):
            return "Bàn xoay + Marker (tắt IMU) • Bám chấm đỏ 360°, quét vật trơn/đối xứng"
        }
    }

    let scene = SCNScene()
    let inspectEye = SCNNode()
    let session = AVCaptureSession()

    private let modelNode = SCNNode()
    private weak var captureDevice: AVCaptureDevice?
    private var activeTargetFPS: Int32 = 0
    private let depthOutput = AVCaptureDepthDataOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private var outputSynchronizer: AVCaptureDataOutputSynchronizer?
    private let queue = DispatchQueue(label: "scan", qos: .userInteractive)
    private let meshQueue = DispatchQueue(label: "mesh", qos: .userInitiated)
    private let relocQueue = DispatchQueue(label: "reloc", qos: .utility)
    private let motion = CMMotionManager()

    private let gpuMesher = MetalTSDFEngine()
    private lazy var fallbackMesher = TSDFMesher()
    private let relocalizer = MarkerRelocalizer()
    private let physicalTracker = PhysicalMarkerTracker()
    private var idleObjectMode: ScanObjectMode = .staticModel
    private var idleMarkerMode: ScanMarkerMode = .noMarker
    private var idleScaleMode: ScanScaleMode = .small
    private var activeObjectMode: ScanObjectMode = .staticModel
    private var activeMarkerMode: ScanMarkerMode = .noMarker
    private var activeScaleMode: ScanScaleMode = .small
    private var currentMirror45 = false
    private var activeMirror45 = false
    private var activeMarkerPreScan = false
    private var preScanInitialized = false
    private var activeMarkerMapLocked = false
    private var isRecordingActive = false
    private var strictMarkers: Bool { activeObjectMode == .staticModel && activeMarkerMode == .marker }
    private var markerGate = MarkerResumeGate()
    private var trustedMarkerIDs = Set<Int>()
    private var lastMarkerTime: Double?
    private var standardFormats: (AVCaptureDevice.Format, AVCaptureDevice.Format)?
    private var lastDeltaPose = matrix_identity_float4x4
    private var lastIntegratedPose = matrix_identity_float4x4
    private var framesSinceIntegrate = 0
    private var cachedYellowWorldPts: [SIMD3<Float>] = []
    private var cachedRedWorldPts: [SIMD3<Float>] = []
    private var lastMesh = MeshData()
    private var meshCellMap: [Int32] = []
    private var liveTriCount = 0
    private var isMeshing = false
    private var lastMeshFinishTime: CFTimeInterval = 0
    private var goodFrameCount = 0
    private var scanGeneration = 0

    private let maxICPPoints = 22000
    private var icpCloud: [Sample] = []
    private var icpSum = SIMD3<Float>()
    private var icpKeys = Set<SIMD3<Int32>>()
    private var pose = matrix_identity_float4x4
    private var lastQuat: simd_quatf?
    private var isRelocBusy = false
    private var lockedMarkerCount = 0
    private var storedKeyframeCount = 0
    private var storedBranchCount = 0
    private var lastRelocPose = matrix_identity_float4x4
    private var hasLastRelocPose = false
    private var isCameraDesired = false
    private var currentSavedScanID: String?
    private var lostFrames = 0
    private var pendingRelocCandidates: [simd_float4x4] = []
    private var pendingVerifyPose: simd_float4x4?
    private var currentDepthLimit: Float = 450
    private var currentROI = CGRect(x: 0.15, y: 0.18, width: 0.70, height: 0.64)
    private var currentPhase: ScanPhase = .idle
    private var frame = 0
    private var rayLUTX: [Float] = []
    private var rayLUTY: [Float] = []
    private var rayLUTW = 0
    private var rayLUTH = 0
    private var rayLUTMirrored = false
    private var filtDepth: [Float] = []
    private var filtW = 0
    private var filtH = 0

    // Chuyển đổi giữa hệ tọa độ camera (+X phải, +Y xuống, +Z tới) và SceneKit (+X phải, +Y lên, -Z tới)
    private let flipMat = simd_float4x4(diagonal: SIMD4<Float>(1, -1, -1, 1))
    // Chuyển đổi giữa hệ tọa độ thiết bị CoreMotion (+X phải, +Y lên, +Z ra màn hình) và camera chân dung
    private let camFromDev = simd_float3x3(diagonal: SIMD3<Float>(-1, -1, 1))
    // Phản xạ + xoay 90° khi gắn gương phẳng 45° trước camera TrueDepth hướng lên đỉnh máy (+Y_dev)
    private let vcamFromDevMirror45 = simd_float3x3(columns: (
        SIMD3<Float>(1, 0, 0),
        SIMD3<Float>(0, 0, 1),
        SIMD3<Float>(0, -1, 0)
    ))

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

        inspectEye.camera = SCNCamera()
        inspectEye.camera?.zNear = 0.01
        inspectEye.camera?.zFar = 8.0
        inspectEye.position = SCNVector3(0, 0, 0.35)
        let inspectLight = SCNLight()
        inspectLight.type = .directional
        inspectLight.intensity = 450
        inspectEye.light = inspectLight
        scene.rootNode.addChildNode(inspectEye)

        scene.rootNode.addChildNode(modelNode)
    }

    func start() {
        enterScanner()
    }

    func enterScanner() {
        queue.async {
            self.isCameraDesired = true
        }
        AVCaptureDevice.requestAccess(for: .video) { ok in
            guard ok else {
                DispatchQueue.main.async { self.status = "Cần cấp quyền Camera để quét 3D" }
                return
            }
            self.queue.async {
                guard self.isCameraDesired else { return }
                if self.captureDevice == nil {
                    self.setup()
                } else {
                    if self.motion.isDeviceMotionAvailable && !self.motion.isDeviceMotionActive {
                        self.motion.deviceMotionUpdateInterval = 1.0 / 60.0
                        self.motion.startDeviceMotionUpdates(using: .xArbitraryZVertical)
                    }
                    if self.currentPhase != .finished && !self.session.isRunning {
                        self.activeTargetFPS = 0
                        self.applyCaptureFPS(self.thermalTargetFPS())
                        self.session.startRunning()
                    }
                }
            }
        }
    }

    func leaveScanner() {
        queue.async {
            self.isCameraDesired = false
            self.missingMarkerDepth()
            if self.session.isRunning {
                self.session.stopRunning()
            }
            if self.motion.isDeviceMotionActive {
                self.motion.stopDeviceMotionUpdates()
            }
        }
    }

    func setDepth(_ v: Float) { queue.async { self.currentDepthLimit = v } }
    func setROI(_ r: CGRect) { queue.async { self.currentROI = r } }
    func setIdleObjectMode(_ m: ScanObjectMode) { queue.async { self.idleObjectMode = m } }
    func setIdleMarkerMode(_ m: ScanMarkerMode) { queue.async { self.idleMarkerMode = m } }
    func setIdleScaleMode(_ s: ScanScaleMode) { queue.async { self.idleScaleMode = s } }
    func setMirror45(_ enabled: Bool) { queue.async { self.currentMirror45 = enabled } }

    private func thermalTargetFPS() -> Int32 {
        switch ProcessInfo.processInfo.thermalState {
        case .critical: return 10
        case .serious: return 12
        default: return 15
        }
    }

    private func applyCaptureFPS(_ fps: Int32) {
        guard activeTargetFPS != fps, let dev = captureDevice else { return }
        let desired = Double(fps)
        var clampedVideo = desired
        let ranges = dev.activeFormat.videoSupportedFrameRateRanges
        if !ranges.isEmpty {
            var bestClamped = ranges[0].minFrameRate
            var bestDist = Double.greatestFiniteMagnitude
            for r in ranges {
                let c = min(r.maxFrameRate, max(r.minFrameRate, desired))
                let dist = abs(c - desired)
                if dist < bestDist {
                    bestDist = dist
                    bestClamped = c
                }
            }
            clampedVideo = max(1.0, bestClamped)
        }
        let videoDuration = CMTime(value: 1, timescale: CMTimeScale(max(1, Int32(round(clampedVideo)))))

        guard (try? dev.lockForConfiguration()) != nil else { return }
        dev.activeVideoMinFrameDuration = videoDuration
        dev.activeVideoMaxFrameDuration = videoDuration

        if let dFormat = dev.activeDepthDataFormat {
            let dRanges = dFormat.videoSupportedFrameRateRanges
            if !dRanges.isEmpty {
                var bestD = dRanges[0].minFrameRate
                var bestDistD = Double.greatestFiniteMagnitude
                for r in dRanges {
                    let c = min(r.maxFrameRate, max(r.minFrameRate, clampedVideo))
                    let dist = abs(c - clampedVideo)
                    if dist < bestDistD {
                        bestDistD = dist
                        bestD = c
                    }
                }
                let dDuration = CMTime(value: 1, timescale: CMTimeScale(max(1, Int32(round(bestD)))))
                dev.activeDepthDataMinFrameDuration = dDuration
            }
        }
        dev.unlockForConfiguration()
        activeTargetFPS = fps
    }

    private func setup() {
        if session.isRunning { return }
        guard let dev = AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front),
              let input = try? AVCaptureDeviceInput(device: dev) else {
            DispatchQueue.main.async { self.status = "Không tìm thấy camera TrueDepth" }
            return
        }
        captureDevice = dev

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
            if vc.isVideoMirrored { vc.isVideoMirrored = false }
        }

        let best = dev.activeFormat.supportedDepthDataFormats
            .filter { CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_DepthFloat32 }
            .max { lhs, rhs in
                let width = CMVideoFormatDescriptionGetDimensions(lhs.formatDescription).width
                return width < CMVideoFormatDescriptionGetDimensions(rhs.formatDescription).width
            }
        if (try? dev.lockForConfiguration()) != nil {
            if let best = best {
                dev.activeDepthDataFormat = best
            }
            if dev.isExposurePointOfInterestSupported {
                dev.exposurePointOfInterest = CGPoint(x: 0.5, y: 0.5)
                if dev.isExposureModeSupported(.continuousAutoExposure) {
                    dev.exposureMode = .continuousAutoExposure
                }
            }
            dev.unlockForConfiguration()
        }

        let sync = AVCaptureDataOutputSynchronizer(dataOutputs: [depthOutput, videoOutput])
        sync.setDelegate(self, queue: queue)
        outputSynchronizer = sync

        session.commitConfiguration()
        guard isCameraDesired else { return }
        activeTargetFPS = 0
        applyCaptureFPS(thermalTargetFPS())
        session.startRunning()
    }

    // Switch only between scans. Keep the calibrated 4:3 depth resolution and target FPS.
    private func configureRingVideo(_ enabled: Bool) {
        guard let device = captureDevice, let depth = device.activeDepthDataFormat else { return }
        let video = device.activeFormat
        func size(_ format: AVCaptureDevice.Format) -> CMVideoDimensions {
            CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        }
        func supportsRate(_ format: AVCaptureDevice.Format) -> Bool {
            format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= 15 && $0.maxFrameRate >= 15 }
        }
        let target: (AVCaptureDevice.Format, AVCaptureDevice.Format)
        if enabled {
            guard standardFormats == nil else { return }
            let candidates = device.formats.filter { format in
                let dimensions = size(format)
                return dimensions.width > size(video).width && dimensions.width <= 1920
                    && dimensions.width * 3 == dimensions.height * 4
                    && CMFormatDescriptionGetMediaSubType(format.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                    && supportsRate(format)
            }.sorted { size($0).width > size($1).width }
            var pair: (AVCaptureDevice.Format, AVCaptureDevice.Format)?
            for candidate in candidates {
                if let match = candidate.supportedDepthDataFormats.first(where: {
                    CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_DepthFloat32
                    && size($0).width == size(depth).width && size($0).height == size(depth).height
                    && supportsRate($0)
                }) {
                    pair = (candidate, match)
                    break
                }
            }
            guard let pair else { return }
            target = pair
        } else {
            guard let standardFormats else { return }
            target = standardFormats
        }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard (try? device.lockForConfiguration()) != nil else { return }
        device.activeFormat = target.0
        device.activeDepthDataFormat = target.1
        device.unlockForConfiguration()
        standardFormats = enabled ? (video, depth) : nil
        rayLUTW = 0
        activeTargetFPS = 0
        applyCaptureFPS(thermalTargetFPS())
    }

    private func resetTrackingBuffers() {
        markerGate = MarkerResumeGate()
        lastMarkerTime = nil
        trustedMarkerIDs.removeAll()
        orbit = ScanOrbit()
        anchor.removeAll(keepingCapacity: false)
        icpCloud.removeAll(keepingCapacity: true)
        icpCloud.reserveCapacity(maxICPPoints)
        icpSum = SIMD3<Float>()
        icpKeys = []
        icpKeys.reserveCapacity(32768)
    }

    func volumeUpPressed() {
        switch phase {
        case .idle:
            if isCurrentModeReady { startScan() }
        case .scanning:
            if isMarkerPreScan { reset() } else { stopScan() }
        case .finished:
            break
        }
    }

    func volumeDownPressed() {
        if phase == .scanning {
            if isMarkerPreScan {
                lockMarkerFramework()
            } else {
                toggleRecording()
            }
        }
    }

    func toggleRecording() {
        guard phase == .scanning, !isMarkerPreScan else { return }
        let next = !isRecording
        if !usesStaticRings {
            isRecording = next
            queue.async {
                self.isRecordingActive = next
                if next { self.framesSinceIntegrate = 99 }
            }
            return
        }
        if next && !isTrackingLocked { return }
        queue.async {
            guard self.currentPhase == .scanning, !self.activeMarkerPreScan,
                  self.isRecordingActive != next else { return }
            guard self.strictMarkers else { return }
            if next {
                guard self.markerGate.ready, self.markerGate.fresh(CACurrentMediaTime()) else { return }
                self.framesSinceIntegrate = 99
            } else {
                self.markerGate = MarkerResumeGate()
            }
            self.isRecordingActive = next
            DispatchQueue.main.async {
                guard self.phase == .scanning else { return }
                self.isRecording = next
                if !next {
                    self.isTrackingLocked = false
                    self.liveOverlayImage = nil
                    self.memorizedRedDots = []
                }
            }
        }
    }

    func lockMarkerFramework() {
        guard phase == .scanning, isMarkerPreScan else { return }
        queue.async {
            guard self.activeMarkerPreScan else { return }
            if self.strictMarkers {
                guard self.physicalTracker.confirmedCount >= MarkerResumeGate.minimum,
                      let last = self.lastMarkerTime, CACurrentMediaTime() - last <= MarkerResumeGate.maxGap else { return }
            }
            let previousIDs = self.trustedMarkerIDs
            let locked = self.physicalTracker.lockAndOptimizeMap()
            guard locked >= 3 else {
                DispatchQueue.main.async {
                    self.lockedPhysicalMarkerCount = locked
                    self.status = "Cần ít nhất 3 marker ổn định (#1, #2, #3) để khóa!"
                }
                return
            }
            let lockedPts = self.physicalTracker.consumeConfirmedWorldPositionsIfChanged()
                ?? self.physicalTracker.globalMarkers.map { $0.pWorld }
            self.meshQueue.sync {}
            self.resetTrackingBuffers()
            self.trustedMarkerIDs = previousIDs
            self.gpuMesher?.reset()
            if self.gpuMesher == nil { self.fallbackMesher.reset() }
            self.relocQueue.async { self.relocalizer.reset() }
            self.cachedYellowWorldPts.removeAll(keepingCapacity: true)
            self.cachedRedWorldPts = lockedPts
            self.lastMesh = MeshData()
            self.liveTriCount = 0
            self.goodFrameCount = 0
            self.isRelocBusy = false
            self.lockedMarkerCount = 0
            self.storedKeyframeCount = 0
            self.storedBranchCount = 0
            self.hasLastRelocPose = false
            self.lastRelocPose = matrix_identity_float4x4
            self.lostFrames = 0
            self.framesSinceIntegrate = 0
            self.pendingRelocCandidates.removeAll(keepingCapacity: true)
            self.pendingVerifyPose = nil
            self.activeMarkerPreScan = false
            self.preScanInitialized = false
            self.activeMarkerMapLocked = true
            self.isRecordingActive = false
            self.lastDeltaPose = matrix_identity_float4x4
            self.lastIntegratedPose = matrix_identity_float4x4
            self.lastQuat = self.currentQuat()

            DispatchQueue.main.async {
                self.isMarkerPreScan = false
                self.isMarkerMapLocked = true
                self.lockedPhysicalMarkerCount = locked
                self.hasStartedFirstShot = false
                self.isRecording = false
                self.isTrackingLocked = false
                self.liveOverlayImage = nil
                self.yellowDots = []
                self.status = self.usesStaticRings ? "Đã khóa \(locked) mốc • Giữ yên" : "ĐÃ KHÓA \(locked) MỐC • Bấm (-) để bắn tia quét vật"
            }
        }
    }

    func startScan() {
        guard phase == .idle, isCurrentModeReady else { return }
        let chosenDepth = depth
        let chosenROI = scanROI
        let chosenObjectMode = objectMode
        let chosenMarkerMode = markerMode
        let chosenScaleMode = scaleMode
        let chosenMirror = mirror45
        let factor: Float = applyScale ? savedScale : 1
        let edges = protectEdges, heat = coverage, loop = enableLoop
        qualityReport = ""
        liveQuality = ""
        let usePreScan = (chosenMarkerMode == .marker && preScanMarkers)
        phase = .scanning
        isMarkerPreScan = usePreScan
        isMarkerMapLocked = false
        lockedPhysicalMarkerCount = 0
        isRecording = false
        isTrackingLocked = false
        hasStartedFirstShot = false
        file = nil
        shareItem = nil
        currentSavedRecordName = nil

        queue.async {
            self.scanGeneration += 1
            self.activeObjectMode = chosenObjectMode
            self.activeMarkerMode = chosenMarkerMode
            self.configureRingVideo(self.strictMarkers)
            self.activeScaleMode = chosenScaleMode
            self.activeScale = factor
            self.activeLoop = loop
            self.gpuMesher?.showCoverage = heat
            self.gpuMesher?.protectEdges = edges
            self.fpsTime = CACurrentMediaTime()
            self.fpsFrames = 0
            self.fps = 0
            self.dropouts = 0
            self.wasLost = false
            self.qualityFrames = 0
            self.integratedFrames = 0
            self.activeMirror45 = chosenMirror
            self.activeMarkerPreScan = usePreScan
            self.preScanInitialized = false
            self.activeMarkerMapLocked = false
            self.isRecordingActive = false
            self.currentSavedScanID = nil
            self.currentDepthLimit = chosenDepth
            self.currentROI = chosenROI
            self.currentPhase = .scanning
            self.resetTrackingBuffers()
            self.meshQueue.sync {}
            self.gpuMesher?.configure(
                voxelSize: chosenScaleMode.voxelSize,
                truncFront: chosenScaleMode.truncFront,
                truncBack: chosenScaleMode.truncBack
            )
            if self.gpuMesher == nil { self.fallbackMesher.reset() }
            self.physicalTracker.reset()
            self.relocQueue.async { self.relocalizer.reset() }
            self.cachedYellowWorldPts.removeAll(keepingCapacity: true)
            self.cachedRedWorldPts.removeAll(keepingCapacity: true)
            self.lastMesh = MeshData()
            self.isMeshing = false
            self.lastMeshFinishTime = 0
            self.liveTriCount = 0
            self.goodFrameCount = 0
            self.isRelocBusy = false
            self.lockedMarkerCount = 0
            self.storedKeyframeCount = 0
            self.storedBranchCount = 0
            self.hasLastRelocPose = false
            self.lastRelocPose = matrix_identity_float4x4
            self.lostFrames = 0
            self.framesSinceIntegrate = 0
            self.pendingRelocCandidates.removeAll(keepingCapacity: true)
            self.pendingVerifyPose = nil
            self.pose = matrix_identity_float4x4
            self.lastDeltaPose = matrix_identity_float4x4
            self.lastIntegratedPose = matrix_identity_float4x4
            self.lastQuat = self.currentQuat()

            if self.isCameraDesired && !self.session.isRunning {
                self.activeTargetFPS = 0
                self.applyCaptureFPS(self.thermalTargetFPS())
                self.session.startRunning()
            } else if self.isCameraDesired {
                self.applyCaptureFPS(self.thermalTargetFPS())
            }

            DispatchQueue.main.async {
                self.modelNode.geometry = nil
                self.liveOverlayImage = nil
                self.previewDots = []
                self.yellowDots = []
                self.memorizedRedDots = []
                self.detectedOverlayMarkers = []
                self.status = usePreScan
                    ? "Quét khung Marker • Tìm ít nhất \(self.usesStaticRings ? 4 : 3) mốc"
                    : (self.usesStaticRings ? "Tìm 4 mốc • Giữ yên" : "Sẵn sàng • Bấm (-) để bắt đầu bắn tia")
            }
        }
    }

    func stopScan() {
        guard phase == .scanning else { return }
        phase = .finished
        isMarkerPreScan = false
        isMarkerMapLocked = false
        isRecording = false
        isTrackingLocked = false
        file = nil
        shareItem = nil

        queue.async {
            self.currentPhase = .finished
            self.activeMarkerPreScan = false
            self.preScanInitialized = false
            self.activeMarkerMapLocked = false
            self.isRecordingActive = false
            let useGPU = (self.gpuMesher != nil)
            let denseSnap = useGPU ? nil : self.fallbackMesher.makeSnapshot()
            let gen = self.scanGeneration
            let scale = useGPU ? self.activeScaleMode.shortLabel : "CPU • voxel 1.5 mm"
            let gain = String(format: "×%.6f", self.activeScale)
            let modeSummary = "\(self.activeObjectMode.rawValue) • \(self.activeMarkerMode.rawValue) • \(scale) • \(gain)"
            let orbitState = !self.activeLoop ? "tắt" : (self.orbit.closed ? "đã khớp" : "chưa xác nhận")
            let report = """
            _gpt_Scan3D • \(Date())
            \(modeSummary) • Gương \(self.activeMirror45)
            Giới hạn \(Int(self.currentDepthLimit)) mm • Giữ mép \(self.gpuMesher?.protectEdges == true)
            Khung đang ghi \(self.qualityFrames) • Lượt tích hợp \(self.integratedFrames) • Lượt mất bám \(self.dropouts)
            Góc ước tính \(self.orbit.degrees)° • Khép vòng \(orbitState)
            \(self.blockSummary())
            """
            if self.session.isRunning {
                self.session.stopRunning()
            }
            // Giải phóng ngay toàn bộ RAM cây nhánh & mốc tracking trước đỉnh Marching Cubes
            self.resetTrackingBuffers()
            self.physicalTracker.reset()
            self.relocQueue.async { self.relocalizer.reset() }
            self.cachedYellowWorldPts.removeAll(keepingCapacity: false)
            self.cachedRedWorldPts.removeAll(keepingCapacity: false)
            self.pendingRelocCandidates.removeAll(keepingCapacity: false)
            self.pendingVerifyPose = nil
            self.lockedMarkerCount = 0
            self.storedKeyframeCount = 0
            self.storedBranchCount = 0
            self.hasLastRelocPose = false
            self.lastRelocPose = matrix_identity_float4x4

            DispatchQueue.main.async {
                self.liveOverlayImage = nil
                self.previewDots = []
                self.yellowDots = []
                self.memorizedRedDots = []
                self.detectedOverlayMarkers = []
                self.status = "Đang hoàn thiện mesh..."
            }

            self.meshQueue.async {
                var finalCellMap: [Int32] = []
                let rawMesh: MeshData
                if let gpu = self.gpuMesher {
                    rawMesh = gpu.extractFinalMeshDirect(minWeight: 12, smoothPasses: 2)
                } else if let dSnap = denseSnap {
                    rawMesh = TSDFMesher.extractMesh(from: dSnap, minWeight: 12, smoothPasses: 2, cellMap: &finalCellMap)
                } else {
                    rawMesh = MeshData()
                }
                let finalMesh = TSDFMesher.removeSmallIslands(rawMesh)
                var centerScn = SIMD3<Float>()
                var maxR: Float = 0.12
                if !finalMesh.vertices.isEmpty {
                    var sum = SIMD3<Float>()
                    for v in finalMesh.vertices { sum += self.flip(v) }
                    centerScn = sum / Float(finalMesh.vertices.count)
                    var maxR2: Float = 0
                    for v in finalMesh.vertices {
                        let d = self.flip(v) - centerScn
                        let r2 = simd_length_squared(d)
                        if r2 > maxR2 { maxR2 = r2 }
                    }
                    maxR = sqrt(maxR2)
                }
                let geo = TSDFMesher.makeSceneGeometry(finalMesh, flip: { self.flip($0) }, offset: -centerScn, alpha: 1.0)
                let triCount = finalMesh.indices.count / 3
                let eyeZ = max(0.32, min(3.5, maxR * 2.4))
                DispatchQueue.main.async {
                    guard self.phase == .finished else { return }
                    SCNTransaction.begin()
                    SCNTransaction.animationDuration = 0
                    if let geo { self.modelNode.geometry = geo }
                    SCNTransaction.commit()
                    self.qualityReport = report + "\n\(triCount) tam giác • \(finalMesh.vertices.count) đỉnh"
                    self.inspectEye.position = SCNVector3(0, 0, eyeZ)
                    self.status = triCount > 0 ? "Hoàn tất: \(triCount) mặt (\(finalMesh.vertices.count) đỉnh)" : "Chưa thu được bề mặt"
                }
                self.queue.async {
                    guard self.scanGeneration == gen else { return }
                    self.lastMesh = finalMesh
                    guard !finalMesh.vertices.isEmpty else { return }
                    Task { @MainActor in
                        ScanLibraryStore.shared.saveScan(mesh: finalMesh, modeSummary: modeSummary) { record in
                            guard let record else {
                                self.status = "Không lưu được vào Local • Hãy xuất file"
                                return
                            }
                            self.queue.async {
                                guard self.scanGeneration == gen else { return }
                                self.currentSavedScanID = record.id
                                DispatchQueue.main.async {
                                    if self.phase == .finished {
                                        self.currentSavedRecordName = record.name
                                        self.status = "Đã lưu Local • \(triCount) mặt (\(finalMesh.vertices.count) đỉnh)"
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    func deleteCurrentAndReset() {
        queue.async {
            let idToDelete = self.currentSavedScanID
            self.currentSavedScanID = nil
            DispatchQueue.main.async {
                if let idToDelete {
                    ScanLibraryStore.shared.delete(id: idToDelete)
                }
                self.reset()
            }
        }
    }

    func reset() {
        phase = .idle
        isMarkerPreScan = false
        isMarkerMapLocked = false
        lockedPhysicalMarkerCount = 0
        isRecording = false
        isTrackingLocked = false
        hasStartedFirstShot = false
        file = nil
        shareItem = nil
        currentSavedRecordName = nil
        queue.async {
            self.scanGeneration += 1
            self.currentPhase = .idle
            self.configureRingVideo(false)
            self.activeMarkerPreScan = false
            self.preScanInitialized = false
            self.activeMarkerMapLocked = false
            self.isRecordingActive = false
            self.currentSavedScanID = nil
            self.meshQueue.sync {}
            self.resetTrackingBuffers()
            self.gpuMesher?.reset()
            if self.gpuMesher == nil { self.fallbackMesher.reset() }
            self.physicalTracker.reset()
            self.relocQueue.async { self.relocalizer.reset() }
            self.cachedYellowWorldPts.removeAll(keepingCapacity: true)
            self.cachedRedWorldPts.removeAll(keepingCapacity: true)
            self.lastMesh = MeshData()
            self.isMeshing = false
            self.lastMeshFinishTime = 0
            self.liveTriCount = 0
            self.goodFrameCount = 0
            self.isRelocBusy = false
            self.lockedMarkerCount = 0
            self.storedKeyframeCount = 0
            self.storedBranchCount = 0
            self.hasLastRelocPose = false
            self.lastRelocPose = matrix_identity_float4x4
            self.lostFrames = 0
            self.framesSinceIntegrate = 0
            self.pendingRelocCandidates.removeAll(keepingCapacity: true)
            self.pendingVerifyPose = nil
            self.pose = matrix_identity_float4x4
            self.lastDeltaPose = matrix_identity_float4x4
            self.lastIntegratedPose = matrix_identity_float4x4
            self.lastQuat = self.currentQuat()

            if self.isCameraDesired {
                self.activeTargetFPS = 0
                self.applyCaptureFPS(self.thermalTargetFPS())
                if !self.session.isRunning {
                    self.session.startRunning()
                }
            }

            DispatchQueue.main.async {
                self.modelNode.geometry = nil
                self.liveOverlayImage = nil
                self.previewDots = []
                self.yellowDots = []
                self.memorizedRedDots = []
                self.detectedOverlayMarkers = []
                self.inspectEye.position = SCNVector3(0, 0, 0.35)
                self.status = "Sẵn sàng quét"
            }
        }
    }

    func export(_ f: Format) {
        let baseName = currentSavedRecordName ?? "scan"
        queue.async { self.write(f, name: baseName, silent: false) }
    }

    private func currentQuat() -> simd_quatf? {
        guard let q = motion.deviceMotion?.attitude.quaternion else { return nil }
        return simd_quatf(ix: Float(q.x), iy: Float(q.y), iz: Float(q.z), r: Float(q.w))
    }

    private func ensureRayLUT(w: Int, h: Int, cal: AVCameraCalibrationData, mirrorX: Bool) {
        if rayLUTW == w && rayLUTH == h && rayLUTMirrored == mirrorX && rayLUTX.count == w * h { return }
        let refW = Float(cal.intrinsicMatrixReferenceDimensions.width)
        let refH = Float(cal.intrinsicMatrixReferenceDimensions.height)
        guard refW > 0, refH > 0 else { return }

        let k = cal.intrinsicMatrix
        let fxRef = k[0][0], fyRef = k[1][1], cxRef = k[2][0], cyRef = k[2][1]
        let sx = Float(w) / refW
        let sy = Float(h) / refH
        let signX: Float = mirrorX ? -1.0 : 1.0

        var invTable: [Float] = []
        if let data = cal.inverseLensDistortionLookupTable {
            invTable = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        }
        let distCenter = SIMD2<Float>(Float(cal.lensDistortionCenter.x), Float(cal.lensDistortionCenter.y))
        let dxMax = max(distCenter.x, refW - distCenter.x)
        let dyMax = max(distCenter.y, refH - distCenter.y)
        let maxRadius = sqrt(dxMax * dxMax + dyMax * dyMax)

        let total = w * h
        rayLUTX = [Float](repeating: 0, count: total)
        rayLUTY = [Float](repeating: 0, count: total)

        let hasTable = invTable.count > 1 && maxRadius > 1e-3
        let countMinus1 = Float(invTable.count - 1)

        for y in 0..<h {
            let pyRef = (Float(y) + 0.5) / sy
            let rowBase = y * w
            for x in 0..<w {
                let pxRef = (Float(x) + 0.5) / sx
                var rx = pxRef
                var ry = pyRef
                if hasTable {
                    let vx = pxRef - distCenter.x
                    let vy = pyRef - distCenter.y
                    let r = sqrt(vx * vx + vy * vy)
                    let mag: Float
                    if r < maxRadius {
                        let scaled = r * countMinus1 / maxRadius
                        let idx = min(invTable.count - 2, max(0, Int(floor(scaled))))
                        let frac = scaled - Float(idx)
                        mag = (1.0 - frac) * invTable[idx] + frac * invTable[idx + 1]
                    } else {
                        mag = invTable[invTable.count - 1]
                    }
                    let safeMag = abs(mag) < 0.35 ? mag : 0
                    rx = distCenter.x + vx * (1.0 + safeMag)
                    ry = distCenter.y + vy * (1.0 + safeMag)
                }
                rayLUTX[rowBase + x] = signX * (rx - cxRef) / fxRef
                rayLUTY[rowBase + x] = (ry - cyRef) / fyRef
            }
        }
        rayLUTW = w
        rayLUTH = h
        rayLUTMirrored = mirrorX
        gpuMesher?.uploadRayLUT(x: rayLUTX, y: rayLUTY, w: w, h: h)
    }

    private func missingMarkerDepth() {
        guard currentPhase == .scanning, strictMarkers else { return }
        if isRecordingActive {
            if !wasLost { dropouts += 1 }
            wasLost = true
            orbit.reject()
        }
        lastMarkerTime = nil
        markerGate = MarkerResumeGate()
        isRecordingActive = false
        DispatchQueue.main.async {
            guard self.phase == .scanning && self.usesStaticRings else { return }
            self.isRecording = false
            self.isTrackingLocked = false
            self.liveOverlayImage = nil
            self.memorizedRedDots = []
            self.detectedOverlayMarkers = []
            self.previewDots = []
            self.status = "Thiếu dữ liệu độ sâu • Giữ yên ở góc cũ"
        }
    }

    func dataOutputSynchronizer(_ synchronizer: AVCaptureDataOutputSynchronizer,
                              didOutput synchronizedDataCollection: AVCaptureSynchronizedDataCollection) {
        guard let syncedDepth = synchronizedDataCollection.synchronizedData(for: depthOutput) as? AVCaptureSynchronizedDepthData,
              !syncedDepth.depthDataWasDropped else {
            // A synchronizer may also deliver video alone between depth frames.
            if let last = lastMarkerTime, CACurrentMediaTime() - last > MarkerResumeGate.maxGap {
                missingMarkerDepth()
            }
            return
        }

        var videoBuffer: CVPixelBuffer? = nil
        if let syncedVideo = synchronizedDataCollection.synchronizedData(for: videoOutput) as? AVCaptureSynchronizedSampleBufferData,
           !syncedVideo.sampleBufferWasDropped {
            videoBuffer = CMSampleBufferGetImageBuffer(syncedVideo.sampleBuffer)
        }

        processFrame(depthData: syncedDepth.depthData, videoBuffer: videoBuffer)
    }

    private func buildVisualFrame(videoBuffer: CVPixelBuffer?,
                                  filtPtr: UnsafePointer<Float>?,
                                  depthBase: UnsafeMutableRawPointer,
                                  depthRow: Int,
                                  w: Int, h: Int,
                                  lo: Float, hi: Float,
                                  roiX0: Int, roiX1: Int, roiY0: Int, roiY1: Int) -> VisualDepthFrame? {
        guard let vb = videoBuffer, CVPixelBufferGetPlaneCount(vb) > 0 else { return nil }
        CVPixelBufferLockBaseAddress(vb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(vb, .readOnly) }
        guard let rawY = CVPixelBufferGetBaseAddressOfPlane(vb, 0) else { return nil }
        let yPtr = UnsafePointer(rawY.assumingMemoryBound(to: UInt8.self))
        let vw = CVPixelBufferGetWidthOfPlane(vb, 0)
        let vh = CVPixelBufferGetHeightOfPlane(vb, 0)
        let yRow = CVPixelBufferGetBytesPerRowOfPlane(vb, 0)
        guard vw > 4, vh > 4 else { return nil }

        let hw = w / 2, hh = h / 2
        let count = hw * hh
        var gray = [UInt8](repeating: 0, count: count)
        var pts3D = [SIMD3<Float>](repeating: SIMD3<Float>(), count: count)

        for hy in 0..<hh {
            let y = hy * 2
            let vy = min(vh - 1, y * vh / h)
            let yLine = yPtr.advanced(by: vy * yRow)
            let dstRow = hy * hw
            let inY = (y >= roiY0 && y <= roiY1)
            for hx in 0..<hw {
                let x = hx * 2
                let vx = min(vw - 1, x * vw / w)
                gray[dstRow + hx] = yLine[vx]
                if inY && x >= roiX0 && x <= roiX1 {
                    let z: Float
                    if let fp = filtPtr {
                        z = fp[y * w + x]
                    } else {
                        z = depthBase.advanced(by: y * depthRow).assumingMemoryBound(to: Float32.self)[x]
                    }
                    if z > lo && z < hi {
                        let lutIdx = y * w + x
                        pts3D[dstRow + hx] = SIMD3<Float>(rayLUTX[lutIdx] * z, rayLUTY[lutIdx] * z, z)
                    }
                }
            }
        }
        return VisualDepthFrame(width: hw, height: hh, gray: gray, pts3D: pts3D)
    }

    private func projectWorldPointsToNorm(_ pts: [SIMD3<Float>],
                                          camPose: simd_float4x4,
                                          fx: Float, fy: Float, cx: Float, cy: Float,
                                          w: Int, h: Int) -> [SIMD2<Float>] {
        guard !pts.isEmpty else { return [] }
        let toCam = camPose.inverse
        let invW = 1.0 / Float(w)
        let invH = 1.0 / Float(h)
        var out: [SIMD2<Float>] = []
        out.reserveCapacity(pts.count)
        for pw in pts {
            let q = toCam * SIMD4<Float>(pw, 1.0)
            guard q.z > 0.08 else { continue }
            let nx = (q.x * fx / q.z + cx) * invW
            let ny = (q.y * fy / q.z + cy) * invH
            if nx >= 0.0 && nx <= 1.0 && ny >= 0.0 && ny <= 1.0 {
                out.append(SIMD2<Float>(nx, ny))
            }
        }
        return out
    }

    private func blockSummary() -> String {
        let blkCount = gpuMesher?.allocatedBlockCount ?? 0
        let blkPct = min(100, blkCount * 100 / MetalTSDFEngine.maxBlocks)
        if gpuMesher == nil { return "CPU • voxel 1.5 mm" }
        if blkPct >= 95 { return "Bộ nhớ khối \(blkPct)% • Nên dừng" }
        return "\(blkCount) khối (\(blkPct)%)"
    }

    private func shouldIntegrateNow(currentPose: simd_float4x4) -> Bool {
        if goodFrameCount < 6 || framesSinceIntegrate >= 8 { return true }
        let tDiff = simd_distance(
            SIMD3<Float>(currentPose.columns.3.x, currentPose.columns.3.y, currentPose.columns.3.z),
            SIMD3<Float>(lastIntegratedPose.columns.3.x, lastIntegratedPose.columns.3.y, lastIntegratedPose.columns.3.z)
        )
        let rDiff = Self.rotationAngle(currentPose, lastIntegratedPose)
        return tDiff >= 0.0015 || rDiff >= 0.012
    }

    private func shouldSkipIdleLiveRaycast(currentPose: simd_float4x4) -> Bool {
        guard goodFrameCount >= 6 else { return false }
        let tDiff = simd_distance(
            SIMD3<Float>(currentPose.columns.3.x, currentPose.columns.3.y, currentPose.columns.3.z),
            SIMD3<Float>(lastIntegratedPose.columns.3.x, lastIntegratedPose.columns.3.y, lastIntegratedPose.columns.3.z)
        )
        let rDiff = Self.rotationAngle(currentPose, lastIntegratedPose)
        return tDiff < 0.0008 && rDiff < 0.006 && framesSinceIntegrate < 6
    }

    // Only a local match to the last accepted marker frame can advance a static scan.
    // A paused candidate is for display only. It cannot move the map or write TSDF.
    private func staticMarkerFrame(_ detections: inout [DetectedPhysicalMarker],
                                   samples: [Sample], qNow: simd_quatf?, now: Double)
        -> (locked: Bool, preview: simd_float4x4, status: String) {
        let seen = detections.count
        let building = activeMarkerPreScan
        let started = !building && goodFrameCount > 0
        let canSeed = !activeMarkerMapLocked && !started && !isRecordingActive
        let required = MarkerResumeGate.minimum
        let previousTime = lastMarkerTime

        func hold(_ reason: String) -> (Bool, simd_float4x4, String) {
            isRecordingActive = false
            markerGate = MarkerResumeGate()
            lastMarkerTime = nil
            lostFrames += 1
            if canSeed && (!building || physicalTracker.confirmedCount < required) {
                physicalTracker.reset()
                if building && !icpCloud.isEmpty { resetTrackingBuffers() }
                trustedMarkerIDs.removeAll()
            }
            let title = building ? "Khung" : (started ? "Tạm dừng" : "Chờ")
            return (false, pose, "\(title) • Thấy \(seen) • \(reason)")
        }

        if isRecordingActive && now - (previousTime ?? -Double.infinity) > MarkerResumeGate.maxGap {
            return hold("Gián đoạn • Về góc cũ")
        }
        guard seen >= required else { return hold("Cần ít nhất \(required) vòng") }
        if !building && samples.count <= 120 { return hold("Thiếu độ sâu vật") }
        if canSeed && physicalTracker.globalMarkers.isEmpty {
            let valid = detections.filter { $0.hasValidDepth }
            guard MarkerResumeGate.spread(valid.map { $0.screenNorm }) else {
                return hold("Cần 4 mốc có độ sâu, trải rộng")
            }
            pose = matrix_identity_float4x4
            lastQuat = qNow
            physicalTracker.updateMap(detected: &detections, pose: pose, frameIndex: frame, allowAddNew: true)
            if building {
                fuse(samples)
                physicalTracker.recordObservation(detected: detections, pose: pose)
            }
            return (false, pose, "Thấy \(seen) vòng • Giữ yên để xác nhận")
        }

        let predicted = predictedPose(qNow: qNow)
        guard let fit = physicalTracker.estimatePose(detected: &detections, predictedPose: predicted,
                                                      allowGlobalSearch: false, widePredRadius: 0.015),
              !fit.isGlobalMatch, fit.inliers >= required, fit.meanErr < 0.0038 else {
            return hold("Về góc cũ, tìm 4 mốc")
        }
        let matched = detections.filter { $0.matchedID > 0 }
        let ids = Set(matched.map { $0.matchedID })
        guard ids.count >= required, MarkerResumeGate.spread(matched.map { $0.screenNorm }),
              trustedMarkerIDs.isEmpty || ids.intersection(trustedMarkerIDs).count >= 3,
              MarkerResumeGate.close(fit.pose, predicted, meters: 0.035, radians: 0.095),
              MarkerResumeGate.close(fit.pose, pose, meters: 0.055, radians: 0.17) else {
            return hold("Góc lệch • Về góc cũ")
        }
        // A locked map can supply pixel-only matches. At grazing angles those
        // alone can fit a wrong pose even with a small 2D residual.
        let grazing = matched.filter { $0.coreAspect >= 2.35 }.count * 2 >= matched.count
        if grazing || matched.filter({ $0.hasValidDepth }).count < 3 {
            let measured = matched.compactMap { detection -> SIMD3<Float>? in
                guard detection.hasValidDepth,
                      let marker = physicalTracker.globalMarkers.first(where: { $0.id == detection.matchedID }) else { return nil }
                let p = fit.pose * SIMD4<Float>(detection.pCam,1)
                let point = SIMD3<Float>(p.x,p.y,p.z)
                return simd_distance(point, marker.pWorld) <= 0.005 ? marker.pWorld : nil
            }
            guard MarkerResumeGate.supportedAtLowAngle(measured, pose: fit.pose, predicted: predicted) else {
                return hold("Góc thấp • Nâng máy tìm lại độ sâu")
            }
        }
        if isRecordingActive && markerGate.ready {
            guard markerGate.acceptsFirstFrame(fit.pose, ids: ids, now: now) else {
                return hold("Góc đã đổi • Giữ yên lại")
            }
            markerGate = MarkerResumeGate()
        }
        lastMarkerTime = now
        let counts = "Thấy \(seen) • Khớp \(ids.count)"
        if !building && !isRecordingActive {
            markerGate.observe(fit.pose, ids: ids, now: now, resuming: started)
            let progress = String(format: "%.1f", markerGate.elapsed)
            let prompt = markerGate.ready ? "Đã bám • Bấm (-)" : "Giữ yên \(progress)/\(started ? "3" : "0.5")s"
            return (markerGate.ready, fit.pose, "\(counts) • \(prompt)")
        }

        lastDeltaPose = fit.pose * pose.inverse
        pose = fit.pose
        lastQuat = qNow
        trustedMarkerIDs = ids
        lostFrames = 0
        if !activeMarkerMapLocked {
            physicalTracker.updateMap(detected: &detections, pose: pose, frameIndex: frame, allowAddNew: true)
            if let updated = physicalTracker.consumeConfirmedWorldPositionsIfChanged() {
                cachedRedWorldPts = updated
            }
        }
        if building {
            physicalTracker.recordObservation(detected: detections, pose: pose)
            let confirmed = physicalTracker.confirmedCount
            return (confirmed >= required, pose, "Khung \(confirmed) mốc • \(counts) • Khóa (-)")
        }
        return (true, pose, "Đang quét • \(counts)")
    }

    private func processFrame(depthData: AVDepthData, videoBuffer: CVPixelBuffer?) {
        if currentPhase == .finished { return }
        frame += 1
        if frame % 30 == 1 {
            applyCaptureFPS(thermalTargetFPS())
        }
        let data = depthData.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        guard let cal = data.cameraCalibrationData else { missingMarkerDepth(); return }
        let map = data.depthDataMap
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard let inputDepth = CVPixelBufferGetBaseAddress(map) else { missingMarkerDepth(); return }
        let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map)
        let row = CVPixelBufferGetBytesPerRow(map)
        let base = workspace.corrected(inputDepth, width: w, height: h, row: row,
                                       factor: currentPhase == .scanning ? activeScale : 1)

        let mirrorNow = (currentPhase == .idle) ? currentMirror45 : activeMirror45
        ensureRayLUT(w: w, h: h, cal: cal, mirrorX: mirrorNow)

        let k = cal.intrinsicMatrix
        let sx = Float(w) / Float(cal.intrinsicMatrixReferenceDimensions.width)
        let sy = Float(h) / Float(cal.intrinsicMatrixReferenceDimensions.height)
        let fx = k[0][0] * sx, fy = k[1][1] * sy, cx = k[2][0] * sx, cy = k[2][1] * sy
        let fxSigned: Float = mirrorNow ? -fx : fx
        let lo: Float = 0.14
        let hi = currentDepthLimit / 1000

        @inline(__always)
        func depthAt(_ x: Int, _ y: Int) -> Float {
            base.advanced(by: y * row).assumingMemoryBound(to: Float32.self)[x]
        }
        @inline(__always)
        func point(_ x: Int, _ y: Int, _ z: Float) -> SIMD3<Float> {
            let idx = y * w + x
            return SIMD3(rayLUTX[idx] * z, rayLUTY[idx] * z, z)
        }

        let effMinX: CGFloat = mirrorNow ? (1.0 - currentROI.maxX) : currentROI.minX
        let effMaxX: CGFloat = mirrorNow ? (1.0 - currentROI.minX) : currentROI.maxX
        let roiX0 = max(2, min(w - 5, Int(floor(effMinX * CGFloat(w)))))
        let roiX1 = max(roiX0 + 2, min(w - 3, Int(ceil(effMaxX * CGFloat(w)))))
        let roiY0 = max(2, min(h - 5, Int(floor(currentROI.minY * CGFloat(h)))))
        let roiY1 = max(roiY0 + 2, min(h - 3, Int(ceil(currentROI.maxY * CGFloat(h)))))

        let recordingNow = (currentPhase == .scanning) && isRecordingActive
        let sampleStride = (currentPhase == .idle) ? idleScaleMode.sampleStride : activeScaleMode.sampleStride
        let capturePreview = (currentPhase == .idle && frame % 2 == 0) || (currentPhase == .scanning && !recordingNow)

        var samples: [Sample] = []
        samples.reserveCapacity(sampleStride == 3 ? 10000 : 20000)
        var previewRaw: [SIMD2<Float>] = []
        if capturePreview { previewRaw.reserveCapacity(8000) }
        var activeFiltPtr: UnsafePointer<Float>? = nil
        let invW = 1.0 / Float(w)
        let invH = 1.0 / Float(h)

        if let gpu = gpuMesher,
           let filtPtr = gpu.filterDepth(base: base, w: w, h: h, bytesPerRow: row, lo: lo, hi: hi,
                                         roiX0: roiX0, roiX1: roiX1, roiY0: roiY0, roiY1: roiY1) {
            activeFiltPtr = filtPtr
            for y in stride(from: roiY0, through: roiY1, by: sampleStride) {
                let fRow = y * w
                for x in stride(from: roiX0, through: roiX1, by: sampleStride) {
                    let z = filtPtr[fRow + x]
                    guard z > lo, z < hi else { continue }
                    let p = point(x, y, z)
                    let i = fRow + x
                    var xs = SIMD2<Int>(-2,2), ys = SIMD2<Int>(-2,2)
                    if gpu.protectEdges {
                        guard let a = ScanQuality.span(filtPtr,i,1,z),
                              let b = ScanQuality.span(filtPtr,i,w,z) else { continue }
                        xs = a; ys = b
                    }
                    let a = filtPtr[i+xs.x], b = filtPtr[i+xs.y]
                    let c = filtPtr[i+ys.x*w], d = filtPtr[i+ys.y*w]
                    guard a > lo, b > lo, c > lo, d > lo,
                          abs(a-z) < 0.005, abs(b-z) < 0.005,
                          abs(c-z) < 0.005, abs(d-z) < 0.005 else { continue }
                    let dx = point(x+xs.y,y,b) - point(x+xs.x,y,a)
                    let dy = point(x,y+ys.y,d) - point(x,y+ys.x,c)
                    var n = simd_normalize(simd_cross(dx,dy))
                    if simd_dot(n, p) > 0 { n = -n }
                    if -simd_dot(n, simd_normalize(p)) > 0.34 {
                        samples.append(Sample(p: p, n: n))
                        if capturePreview {
                            previewRaw.append(SIMD2<Float>(Float(x) * invW, Float(y) * invH))
                        }
                    }
                }
            }
        } else {
            // A failed Metal frame must never fuse the prior depth buffer.
            if gpuMesher != nil { return }
            let hw = w / 2, hh = h / 2
            if filtW != hw || filtH != hh || filtDepth.count != hw * hh {
                filtDepth = [Float](repeating: 0, count: hw * hh)
                filtW = hw
                filtH = hh
            }
            if hw > 2 && hh > 2 {
                for hx in 0..<hw {
                    filtDepth[hx] = 0
                    filtDepth[(hh - 1) * hw + hx] = 0
                }
                for hy in 0..<hh {
                    filtDepth[hy * hw] = 0
                    filtDepth[hy * hw + (hw - 1)] = 0
                }
                for hy in 1..<(hh - 1) {
                    let y = hy * 2
                    let fRow = hy * hw
                    for hx in 1..<(hw - 1) {
                        let x = hx * 2
                        if x < roiX0 - 2 || x > roiX1 + 2 || y < roiY0 - 2 || y > roiY1 + 2 {
                            filtDepth[fRow + hx] = 0
                            continue
                        }
                        let zc = depthAt(x, y)
                        guard zc > lo, zc < hi else {
                            filtDepth[fRow + hx] = 0
                            continue
                        }
                        var sumZ: Float = 0
                        var sumW: Float = 0
                        for dy in -1...1 {
                            let wy: Float = (dy == 0) ? 2.0 : 1.0
                            let yy = y + dy
                            for dx in -1...1 {
                                let wx: Float = (dx == 0) ? 2.0 : 1.0
                                let zn = depthAt(x + dx, yy)
                                guard zn > lo, zn < hi else { continue }
                                let dz = zn - zc
                                if abs(dz) < 0.003 {
                                    let wgt = wx * wy / (1.0 + dz * dz * 250000.0)
                                    sumZ += zn * wgt
                                    sumW += wgt
                                }
                            }
                        }
                        filtDepth[fRow + hx] = sumW > 0 ? (sumZ / sumW) : zc
                    }
                }
                for hy in 1..<(hh - 1) {
                    let y = hy * 2
                    guard y >= roiY0 && y <= roiY1 else { continue }
                    let fRow = hy * hw
                    for hx in 1..<(hw - 1) {
                        let x = hx * 2
                        guard x >= roiX0 && x <= roiX1 else { continue }
                        let z = filtDepth[fRow + hx]
                        guard z > lo, z < hi else { continue }
                        let p = point(x, y, z)
                        let a = filtDepth[fRow + hx - 1]
                        let b = filtDepth[fRow + hx + 1]
                        let c = filtDepth[fRow - hw + hx]
                        let d = filtDepth[fRow + hw + hx]
                        guard a > lo, b > lo, c > lo, d > lo,
                              abs(a - z) < 0.005, abs(b - z) < 0.005,
                              abs(c - z) < 0.005, abs(d - z) < 0.005 else { continue }
                        var n = simd_normalize(simd_cross(point(x + 2, y, b) - point(x - 2, y, a),
                                                          point(x, y + 2, d) - point(x, y - 2, c)))
                        if simd_dot(n, p) > 0 { n = -n }
                        if -simd_dot(n, simd_normalize(p)) > 0.34 {
                            samples.append(Sample(p: p, n: n))
                            if capturePreview {
                                previewRaw.append(SIMD2<Float>(Float(x) * invW, Float(y) * invH))
                            }
                        }
                    }
                }
            }
        }

        let shouldRunPhysicalMarkers: Bool = (currentPhase == .idle)
            ? !(idleObjectMode == .staticModel && idleMarkerMode == .noMarker)
            : !(activeObjectMode == .staticModel && activeMarkerMode == .noMarker)

        let markerPriorityMode: Bool = (currentPhase == .idle)
            ? (idleMarkerMode == .marker)
            : (activeMarkerMode == .marker)

        let detectMarkersThisFrame = shouldRunPhysicalMarkers && ((currentPhase == .idle && frame % 2 == 0) || currentPhase == .scanning)
        var detectedPhysical: [DetectedPhysicalMarker] = []
        if detectMarkersThisFrame {
            detectedPhysical = physicalTracker.detect(
                videoBuffer: videoBuffer,
                filtPtr: activeFiltPtr,
                depthBase: base,
                depthRow: row,
                w: w,
                h: h,
                lo: lo,
                hi: hi,
                rayLUTX: rayLUTX,
                rayLUTY: rayLUTY,
                markerPriorityMode: markerPriorityMode,
                staticRings: markerPriorityMode && (currentPhase == .idle ? idleObjectMode == .staticModel : strictMarkers)
            )
        }

        let thermal = ProcessInfo.processInfo.thermalState
        let liveDownscale = (thermal == .serious || thermal == .critical) ? 3 : 2
        let wantLiveRender = (goodFrameCount <= 2) || (frame % 2 == 0)
        let baseInterval: CFTimeInterval = liveTriCount >= 80000 ? 0.55 : (liveTriCount >= 35000 ? 0.35 : 0.20)
        let thermalInterval: CFTimeInterval = (thermal == .critical) ? 0.70 : ((thermal == .serious) ? 0.45 : 0.0)
        let liveInterval = max(baseInterval, thermalInterval)
        let thermalNote = (thermal == .serious || thermal == .critical) ? " • Máy nóng" : ""
        let now = CACurrentMediaTime()

        var message = currentPhase == .scanning
            ? "Đưa vật vào khung (14–\(Int(currentDepthLimit / 10)) cm)" + thermalNote
            : (icpCloud.isEmpty
                ? (shouldRunPhysicalMarkers && !detectedPhysical.isEmpty
                    ? "Xem trước: \(samples.count) điểm • \(detectedPhysical.count) marker đỏ"
                    : "Xem trước: \(samples.count) điểm")
                : "Đã dừng: \(lastMesh.indices.count / 3) mặt")

        var gpuLiveImg: UIImage?
        var integratedThisFrame = false
        var skippedLiveRenderForHold = false
        var trackingLockedNow = false
        var hasFirstShotNow = !icpCloud.isEmpty
        let qNow = currentQuat()

        func integrateMarkerFrame() {
            fuse(samples)
            goodFrameCount += 1
            let doIntegrate = shouldIntegrateNow(currentPose: pose)
            if let gpu = gpuMesher {
                if doIntegrate {
                    gpuLiveImg = gpu.integrateAndRenderLive(
                        samples: samples, pose: pose,
                        w: w, h: h, cal: cal, lo: lo, hi: hi,
                        minDepth: 0.08, maxDepth: hi + 0.08,
                        roiX0: roiX0, roiX1: roiX1, roiY0: roiY0, roiY1: roiY1,
                        renderLive: wantLiveRender, liveDownscale: liveDownscale,
                        mirrorX: mirrorNow
                    )
                    lastIntegratedPose = pose
                    framesSinceIntegrate = 0
                    integratedThisFrame = true
                } else {
                    framesSinceIntegrate += 1
                    skippedLiveRenderForHold = shouldSkipIdleLiveRaycast(currentPose: pose)
                }
            } else if doIntegrate {
                fallbackMesher.integrate(samples: samples, pose: pose)
                integratedThisFrame = true
                lastIntegratedPose = pose
                framesSinceIntegrate = 0
            } else {
                framesSinceIntegrate += 1
            }
        }

        let guardedScan = currentPhase == .scanning && strictMarkers
        var previewPose: simd_float4x4?
        if guardedScan {
            let result = staticMarkerFrame(&detectedPhysical, samples: samples, qNow: qNow, now: now)
            trackingLockedNow = result.locked
            previewPose = result.preview
            message = result.status + thermalNote
            if activeMarkerPreScan {
                hasFirstShotNow = false
                let count = physicalTracker.confirmedCount
                DispatchQueue.main.async {
                    if self.phase == .scanning && self.isMarkerPreScan && self.lockedPhysicalMarkerCount != count {
                        self.lockedPhysicalMarkerCount = count
                    }
                }
            } else if recordingNow && isRecordingActive && result.locked {
                // Geometry can measure loop agreement, never override the trusted marker pose.
                _ = loopPose(pose, samples: samples, fx: fxSigned, fy: fy, cx: cx, cy: cy, w: w, h: h, hi: hi)
                integrateMarkerFrame()
                hasFirstShotNow = true
            }
        } else if currentPhase == .scanning && activeMarkerPreScan {
            // Bước 1: Quét khung Marker trước (KHÔNG ghi TSDF, gom quan sát đa góc để Bundle Adjustment)
            let depthDetCount = detectedPhysical.filter { $0.hasValidDepth }.count
            if !preScanInitialized {
                if depthDetCount >= 3 {
                    pose = matrix_identity_float4x4
                    lastDeltaPose = matrix_identity_float4x4
                    lastQuat = qNow
                    preScanInitialized = true
                    fuse(samples)
                    physicalTracker.updateMap(detected: &detectedPhysical, pose: pose, frameIndex: frame, allowAddNew: true)
                    physicalTracker.recordObservation(detected: detectedPhysical, pose: pose)
                    if let updatedRed = physicalTracker.consumeConfirmedWorldPositionsIfChanged() {
                        cachedRedWorldPts = updatedRed
                    }
                    let conf = physicalTracker.confirmedCount
                    trackingLockedNow = true
                    message = "KHUNG MARKER: \(conf) mốc ổn định • Lia chậm quanh vật • Bấm (-) để khóa"
                    DispatchQueue.main.async { self.lockedPhysicalMarkerCount = conf }
                } else {
                    message = "KHUNG MARKER: Đưa thấy >=3 marker đỏ rõ ràng (hiện có \(depthDetCount))"
                }
            } else {
                let pred = predictedPose(qNow: qNow)
                if let mEst = physicalTracker.estimatePose(
                    detected: &detectedPhysical,
                    predictedPose: pred,
                    allowGlobalSearch: true,
                    widePredRadius: 0.030
                ) {
                    var chosenPose = mEst.pose
                    if samples.count > 120,
                       let icp = align(samples, initPose: mEst.pose, fx: fxSigned, fy: fy, cx: cx, cy: cy, w: w, h: h, maxDepth: hi,
                                       roiX0: roiX0, roiX1: roiX1, roiY0: roiY0, roiY1: roiY1),
                       !icp.isDegenerate, icp.rms < 0.0022,
                       simd_distance(SIMD3(icp.pose.columns.3.x, icp.pose.columns.3.y, icp.pose.columns.3.z),
                                     SIMD3(mEst.pose.columns.3.x, mEst.pose.columns.3.y, mEst.pose.columns.3.z)) < 0.005 {
                        chosenPose = icp.pose
                    }
                    lastDeltaPose = chosenPose * pose.inverse
                    pose = chosenPose
                    lastQuat = qNow
                    lostFrames = 0
                    trackingLockedNow = true
                    let allowAdd = (mEst.meanErr < 0.0038 && mEst.inliers >= 3)
                    physicalTracker.updateMap(detected: &detectedPhysical, pose: pose, frameIndex: frame, allowAddNew: allowAdd)
                    physicalTracker.recordObservation(detected: detectedPhysical, pose: pose)
                    if let updatedRed = physicalTracker.consumeConfirmedWorldPositionsIfChanged() {
                        cachedRedWorldPts = updatedRed
                    }
                    let conf = physicalTracker.confirmedCount
                    message = "KHUNG MARKER: \(conf) mốc (đang thấy \(mEst.inliers)) • Bấm (-) khóa khung"
                    DispatchQueue.main.async { self.lockedPhysicalMarkerCount = conf }
                } else {
                    lostFrames += 1
                    let conf = physicalTracker.confirmedCount
                    message = "KHUNG MARKER: \(conf) mốc • Đưa thấy >=3 mốc đã nhớ để nối tiếp"
                    DispatchQueue.main.async { self.lockedPhysicalMarkerCount = conf }
                }
            }
            hasFirstShotNow = false
        } else if currentPhase == .scanning {
            if icpCloud.isEmpty {
                if activeMarkerMapLocked {
                    let pred = predictedPose(qNow: qNow)
                    let mEst = physicalTracker.estimatePose(
                        detected: &detectedPhysical,
                        predictedPose: pred,
                        allowGlobalSearch: true,
                        widePredRadius: 0.035
                    )
                    if let mEst {
                        pose = mEst.pose
                        lastQuat = qNow
                        trackingLockedNow = true
                        if recordingNow && samples.count > 120 {
                            goodFrameCount = 1
                            fuse(samples)
                            hasFirstShotNow = true
                            if let gpu = gpuMesher {
                                gpuLiveImg = gpu.integrateAndRenderLive(
                                    samples: samples, pose: pose,
                                    w: w, h: h, cal: cal, lo: lo, hi: hi,
                                    minDepth: 0.08, maxDepth: hi + 0.08,
                                    roiX0: roiX0, roiX1: roiX1, roiY0: roiY0, roiY1: roiY1,
                                    renderLive: wantLiveRender, liveDownscale: liveDownscale,
                                    mirrorX: mirrorNow
                                )
                                integratedThisFrame = true
                                lastIntegratedPose = pose
                                framesSinceIntegrate = 0
                            } else {
                                fallbackMesher.integrate(samples: samples, pose: pose)
                                integratedThisFrame = true
                            }
                            if !isRelocBusy,
                               let vf = buildVisualFrame(videoBuffer: videoBuffer, filtPtr: activeFiltPtr, depthBase: base, depthRow: row,
                                                         w: w, h: h, lo: lo, hi: hi, roiX0: roiX0, roiX1: roiX1, roiY0: roiY0, roiY1: roiY1) {
                                lastRelocPose = pose
                                hasLastRelocPose = true
                                scheduleRelocUpdate(visualFrame: vf, pose: pose, attitude: qNow, gen: scanGeneration)
                            }
                            message = "ĐANG QUÉT (Khóa \(mEst.inliers)/\(physicalTracker.confirmedCount) đỏ) • \(blockSummary())" + thermalNote
                        } else {
                            message = "ĐÃ BÁM KHUNG (\(mEst.inliers)/\(physicalTracker.confirmedCount) đỏ) • Bấm (-) bắn tia" + thermalNote
                        }
                    } else {
                        message = "CHỜ KHUNG • Đưa thấy >=3 mốc đỏ đã khóa (\(physicalTracker.confirmedCount) mốc)" + thermalNote
                    }
                } else if !recordingNow {
                    message = (shouldRunPhysicalMarkers && !detectedPhysical.isEmpty
                        ? "Sẵn sàng • \(samples.count) điểm • \(detectedPhysical.count) marker đỏ • Bấm (-)"
                        : "Sẵn sàng • \(samples.count) điểm • Bấm (-) để bắn tia") + thermalNote
                } else if samples.count > 120 {
                    goodFrameCount = 1
                    fuse(samples)
                    hasFirstShotNow = true
                    trackingLockedNow = true
                    if let gpu = gpuMesher {
                        gpuLiveImg = gpu.integrateAndRenderLive(
                            samples: samples, pose: pose,
                            w: w, h: h, cal: cal, lo: lo, hi: hi,
                            minDepth: 0.08, maxDepth: hi + 0.08,
                            roiX0: roiX0, roiX1: roiX1, roiY0: roiY0, roiY1: roiY1,
                            renderLive: wantLiveRender, liveDownscale: liveDownscale,
                            mirrorX: mirrorNow
                        )
                        integratedThisFrame = true
                        lastIntegratedPose = pose
                        framesSinceIntegrate = 0
                    } else {
                        fallbackMesher.integrate(samples: samples, pose: pose)
                        integratedThisFrame = true
                    }
                    lastQuat = qNow
                    if shouldRunPhysicalMarkers && !detectedPhysical.isEmpty {
                        physicalTracker.updateMap(detected: &detectedPhysical, pose: pose, frameIndex: frame, allowAddNew: true)
                        if let updatedRed = physicalTracker.consumeConfirmedWorldPositionsIfChanged() {
                            cachedRedWorldPts = updatedRed
                        }
                    }
                    if !isRelocBusy,
                       let vf = buildVisualFrame(videoBuffer: videoBuffer, filtPtr: activeFiltPtr, depthBase: base, depthRow: row,
                                                 w: w, h: h, lo: lo, hi: hi, roiX0: roiX0, roiX1: roiX1, roiY0: roiY0, roiY1: roiY1) {
                        lastRelocPose = pose
                        hasLastRelocPose = true
                        scheduleRelocUpdate(visualFrame: vf, pose: pose, attitude: qNow, gen: scanGeneration)
                    }
                    message = "ĐANG QUÉT • \(blockSummary()) • 0 mốc vàng" + thermalNote
                }
            } else if samples.count > 120 {
                let pred = predictedPose(qNow: qNow)
                let allowGlobalMarker = shouldRunPhysicalMarkers && (lostFrames > 0 || activeMarkerMode == .marker || activeObjectMode == .turntable)
                let widePredRadius: Float = (activeObjectMode == .turntable) ? 0.032 : 0.020
                let markerEst = shouldRunPhysicalMarkers
                    ? physicalTracker.estimatePose(
                        detected: &detectedPhysical,
                        predictedPose: pred,
                        allowGlobalSearch: allowGlobalMarker,
                        widePredRadius: widePredRadius
                    )
                    : nil

                if let mEst = markerEst {
                    let prevPose = pose
                    let icpRes = align(samples, initPose: mEst.pose, fx: fxSigned, fy: fy, cx: cx, cy: cy, w: w, h: h, maxDepth: hi,
                                       roiX0: roiX0, roiX1: roiX1, roiY0: roiY0, roiY1: roiY1)
                    var chosenPose = mEst.pose
                    var allowMapAdd = (mEst.meanErr < 0.0038 && mEst.inliers >= 3)
                    if let icp = icpRes {
                        let tDiff = simd_distance(
                            SIMD3(icp.pose.columns.3.x, icp.pose.columns.3.y, icp.pose.columns.3.z),
                            SIMD3(mEst.pose.columns.3.x, mEst.pose.columns.3.y, mEst.pose.columns.3.z)
                        )
                        let rDiff = Self.rotationAngle(icp.pose, mEst.pose)
                        if !icp.isDegenerate && icp.rms < 0.0022 && tDiff < 0.006 && rDiff < 0.06 {
                            chosenPose = icp.pose
                            allowMapAdd = true
                        }
                    }

                    if recordingNow && mEst.meanErr < 0.0038 {
                        chosenPose = loopPose(chosenPose, samples: samples, fx: fxSigned, fy: fy, cx: cx, cy: cy, w: w, h: h, hi: hi)
                    }
                    lastDeltaPose = chosenPose * prevPose.inverse
                    pose = chosenPose
                    lastQuat = qNow
                    lostFrames = 0
                    trackingLockedNow = true
                    pendingVerifyPose = nil
                    pendingRelocCandidates.removeAll(keepingCapacity: true)

                    if recordingNow {
                        let goodFit = (mEst.meanErr < 0.0038) || ((icpRes?.rms ?? 1.0) < 0.0022)
                        if goodFit {
                            integrateMarkerFrame()
                            if !isRelocBusy && shouldCaptureRelocKeyframe(currentPose: pose),
                               let vf = buildVisualFrame(videoBuffer: videoBuffer, filtPtr: activeFiltPtr, depthBase: base, depthRow: row,
                                                         w: w, h: h, lo: lo, hi: hi, roiX0: roiX0, roiX1: roiX1, roiY0: roiY0, roiY1: roiY1) {
                                lastRelocPose = pose
                                hasLastRelocPose = true
                                scheduleRelocUpdate(visualFrame: vf, pose: pose, attitude: qNow, gen: scanGeneration)
                            }
                        }
                        physicalTracker.updateMap(detected: &detectedPhysical, pose: pose, frameIndex: frame, allowAddNew: allowMapAdd)
                        if let updatedRed = physicalTracker.consumeConfirmedWorldPositionsIfChanged() {
                            cachedRedWorldPts = updatedRed
                        }
                        message = "ĐANG QUÉT (Đỏ \(mEst.inliers)/\(physicalTracker.confirmedCount)) • \(blockSummary())" + thermalNote
                    } else {
                        if allowMapAdd && !detectedPhysical.isEmpty {
                            physicalTracker.updateMap(detected: &detectedPhysical, pose: pose, frameIndex: frame, allowAddNew: true)
                            if let updatedRed = physicalTracker.consumeConfirmedWorldPositionsIfChanged() {
                                cachedRedWorldPts = updatedRed
                            }
                        }
                        message = "ĐÃ BÁM (Đỏ \(mEst.inliers)/\(physicalTracker.confirmedCount)) • Bấm (-) quét tiếp • \(blockSummary())" + thermalNote
                    }
                } else {
                    let rotDiff = Self.rotationAngle(pred, pose)
                    let res = align(samples, initPose: pred, fx: fxSigned, fy: fy, cx: cx, cy: cy, w: w, h: h, maxDepth: hi,
                                    roiX0: roiX0, roiX1: roiX1, roiY0: roiY0, roiY1: roiY1)
                        ?? ((rotDiff > 0.02 || activeObjectMode == .turntable)
                            ? align(samples, initPose: pose, fx: fxSigned, fy: fy, cx: cx, cy: cy, w: w, h: h, maxDepth: hi,
                                    roiX0: roiX0, roiX1: roiX1, roiY0: roiY0, roiY1: roiY1)
                            : nil)
                    if let res {
                        let prevPose = pose
                        pose = recordingNow && res.rms < 0.0022
                                ? loopPose(res.pose, samples: samples, fx: fxSigned, fy: fy, cx: cx, cy: cy, w: w, h: h, hi: hi)
                                : res.pose
                        lastDeltaPose = pose * prevPose.inverse
                        lastQuat = qNow
                        lostFrames = 0
                        trackingLockedNow = true
                        pendingVerifyPose = nil
                        pendingRelocCandidates.removeAll(keepingCapacity: true)
                        if recordingNow {
                            if res.rms < 0.0025 { fuse(samples) }
                            if res.rms < 0.0022 {
                                goodFrameCount += 1
                                let doIntegrate = shouldIntegrateNow(currentPose: pose)
                                if let gpu = gpuMesher {
                                    if doIntegrate {
                                        gpuLiveImg = gpu.integrateAndRenderLive(
                                            samples: samples, pose: pose,
                                            w: w, h: h, cal: cal, lo: lo, hi: hi,
                                            minDepth: 0.08, maxDepth: hi + 0.08,
                                            roiX0: roiX0, roiX1: roiX1, roiY0: roiY0, roiY1: roiY1,
                                            renderLive: wantLiveRender, liveDownscale: liveDownscale,
                                            mirrorX: mirrorNow
                                        )
                                        lastIntegratedPose = pose
                                        framesSinceIntegrate = 0
                                        integratedThisFrame = true
                                    } else {
                                        framesSinceIntegrate += 1
                                        skippedLiveRenderForHold = shouldSkipIdleLiveRaycast(currentPose: pose)
                                    }
                                } else if doIntegrate {
                                    fallbackMesher.integrate(samples: samples, pose: pose)
                                    integratedThisFrame = true
                                    lastIntegratedPose = pose
                                    framesSinceIntegrate = 0
                                } else {
                                    framesSinceIntegrate += 1
                                }
                                if shouldRunPhysicalMarkers && res.rms < 0.0022 && !detectedPhysical.isEmpty {
                                    physicalTracker.updateMap(detected: &detectedPhysical, pose: pose, frameIndex: frame, allowAddNew: true)
                                    if let updatedRed = physicalTracker.consumeConfirmedWorldPositionsIfChanged() {
                                        cachedRedWorldPts = updatedRed
                                    }
                                }
                                if !isRelocBusy && shouldCaptureRelocKeyframe(currentPose: pose),
                                   let vf = buildVisualFrame(videoBuffer: videoBuffer, filtPtr: activeFiltPtr, depthBase: base, depthRow: row,
                                                             w: w, h: h, lo: lo, hi: hi, roiX0: roiX0, roiX1: roiX1, roiY0: roiY0, roiY1: roiY1) {
                                    lastRelocPose = pose
                                    hasLastRelocPose = true
                                    scheduleRelocUpdate(visualFrame: vf, pose: pose, attitude: qNow, gen: scanGeneration)
                                }
                            }
                            let pmCount = physicalTracker.confirmedCount
                            let markerSuffix = (shouldRunPhysicalMarkers && pmCount > 0) ? "\(pmCount) đỏ" : "\(storedBranchCount)n/\(storedKeyframeCount)a"
                            let degNote = res.isDegenerate ? " • Khóa trục" : ""
                            message = (gpuMesher != nil
                                ? "ĐANG QUÉT • \(blockSummary()) • \(markerSuffix)\(degNote)"
                                : "ĐANG QUÉT • \(liveTriCount) mặt • \(markerSuffix)\(degNote)") + thermalNote
                        } else {
                            if shouldRunPhysicalMarkers && res.rms < 0.0022 && !detectedPhysical.isEmpty {
                                physicalTracker.updateMap(detected: &detectedPhysical, pose: pose, frameIndex: frame, allowAddNew: true)
                                if let updatedRed = physicalTracker.consumeConfirmedWorldPositionsIfChanged() {
                                    cachedRedWorldPts = updatedRed
                                }
                            }
                            let degNote = res.isDegenerate ? " • Khóa trục" : ""
                            message = "ĐÃ BÁM • Bấm (-) quét tiếp • \(blockSummary())\(degNote)" + thermalNote
                        }
                    } else {
                        lostFrames += 1
                        var recovered = false
                        let checkedSamples = max(1, (samples.count + 3) / 4)
                        let minRelocPairs = min(150, max(75, checkedSamples / 3))
                        func isRelocFitValid(rms: Float, inlierRatio: Float, overlapRatio: Float, count: Int, isDegenerate: Bool, rmsFull: Float, rmsPartial: Float) -> Bool {
                            let fullOK = (rms < rmsFull && inlierRatio >= 0.42 && count >= minRelocPairs)
                            let partialOK = (rms < rmsPartial && overlapRatio >= 0.58 && count >= 65 && !isDegenerate)
                            return fullOK || partialOK
                        }

                        if let verify = pendingVerifyPose {
                            pendingVerifyPose = nil
                            if let confirmed = align(samples, initPose: verify, fx: fxSigned, fy: fy, cx: cx, cy: cy, w: w, h: h, maxDepth: hi,
                                                     roiX0: roiX0, roiX1: roiX1, roiY0: roiY0, roiY1: roiY1),
                               isRelocFitValid(rms: confirmed.rms, inlierRatio: confirmed.inlierRatio, overlapRatio: confirmed.overlapRatio,
                                               count: confirmed.count, isDegenerate: confirmed.isDegenerate, rmsFull: 0.0021, rmsPartial: 0.0018) {
                                lastDeltaPose = matrix_identity_float4x4
                                pose = confirmed.pose
                                lastQuat = qNow
                                lostFrames = 0
                                trackingLockedNow = true
                                pendingRelocCandidates.removeAll(keepingCapacity: true)
                                recovered = true
                                message = (recordingNow
                                    ? "ĐÃ BÁM LẠI! • \(blockSummary()) • \(storedBranchCount)n/\(storedKeyframeCount)a"
                                    : "ĐÃ BÁM LẠI! • Bấm (-) quét tiếp • \(blockSummary())") + thermalNote
                            }
                        } else if !pendingRelocCandidates.isEmpty {
                            let cands = pendingRelocCandidates
                            pendingRelocCandidates.removeAll(keepingCapacity: true)
                            var bestPose: simd_float4x4?
                            var bestCount = 0
                            var bestRms: Float = .greatestFiniteMagnitude
                            for cand in cands {
                                if let fit = align(samples, initPose: cand, fx: fxSigned, fy: fy, cx: cx, cy: cy, w: w, h: h, maxDepth: hi,
                                                   roiX0: roiX0, roiX1: roiX1, roiY0: roiY0, roiY1: roiY1, wideCapture: true),
                                   isRelocFitValid(rms: fit.rms, inlierRatio: fit.inlierRatio, overlapRatio: fit.overlapRatio,
                                                   count: fit.count, isDegenerate: fit.isDegenerate, rmsFull: 0.0022, rmsPartial: 0.0019) {
                                    if fit.count > bestCount || (fit.count == bestCount && fit.rms < bestRms) {
                                        bestPose = fit.pose
                                        bestCount = fit.count
                                        bestRms = fit.rms
                                    }
                                }
                            }
                            if let bestPose {
                                pendingVerifyPose = bestPose
                            }
                        }
                        if !recovered {
                            if pendingVerifyPose == nil && lostFrames >= 2 && !isRelocBusy && storedKeyframeCount >= 1,
                               let vf = buildVisualFrame(videoBuffer: videoBuffer, filtPtr: activeFiltPtr, depthBase: base, depthRow: row,
                                                         w: w, h: h, lo: lo, hi: hi, roiX0: roiX0, roiX1: roiX1, roiY0: roiY0, roiY1: roiY1) {
                                scheduleRelocSearch(visualFrame: vf, attitude: qNow, gen: scanGeneration)
                            }
                            let pmCount = physicalTracker.confirmedCount
                            let prefix = recordingNow ? "MẤT BÁM" : "TẠM DỪNG"
                            message = (pendingVerifyPose != nil
                                ? "\(prefix) • Đang xác nhận góc bám..."
                                : ((shouldRunPhysicalMarkers && pmCount >= 3)
                                    ? "\(prefix) • Đưa thấy >=3 marker đỏ (\(pmCount) đã nhớ)"
                                    : (storedKeyframeCount >= 1
                                        ? "\(prefix) • Tìm nhánh (\(storedBranchCount) nhánh/\(storedKeyframeCount) ảnh)"
                                        : "\(prefix) • Đưa chậm về góc cũ"))) + thermalNote
                        }
                    }
                }
            }
        }

        if currentPhase == .scanning && recordingNow && !activeMarkerPreScan {
            qualityFrames += 1
            if integratedThisFrame { integratedFrames += 1 }
            if hasFirstShotNow && !trackingLockedNow {
                if !wasLost { dropouts += 1 }
                wasLost = true
                orbit.reject()
            } else { wasLost = false }
            if activeLoop && anchor.isEmpty && trackingLockedNow && hasFirstShotNow && samples.count > 120 {
                let step = max(1,(samples.count+47999)/48000)
                pivot = .zero
                for i in stride(from: 0, to: samples.count, by: step) {
                    let a = pose * SIMD4<Float>(samples[i].p,1)
                    let b = pose * SIMD4<Float>(samples[i].n,0)
                    let point = SIMD3<Float>(a.x,a.y,a.z)
                    anchor.append(Sample(p: point,n: SIMD3(b.x,b.y,b.z)))
                    pivot += point
                }
                pivot /= Float(anchor.count)
                _ = orbit.observe(pose)
            }
        }
        let displayPose = previewPose ?? pose
        let canProject = !guardedScan || trackingLockedNow
        if currentPhase == .scanning && hasFirstShotNow && canProject {
            if let gpu = gpuMesher {
                if !integratedThisFrame && wantLiveRender && (!skippedLiveRenderForHold || gpu.showCoverage) {
                    gpuLiveImg = gpu.renderLiveWaxImage(
                        camPose: displayPose,
                        fx: fxSigned, fy: fy, cx: cx, cy: cy,
                        w: w, h: h,
                        minDepth: 0.08, maxDepth: hi + 0.08,
                        roiX0: roiX0, roiX1: roiX1, roiY0: roiY0, roiY1: roiY1,
                        liveDownscale: liveDownscale
                    )
                }
            } else if !isMeshing && fallbackMesher.hasPendingMeshUpdate && (now - lastMeshFinishTime >= liveInterval),
                      let snap = fallbackMesher.makeSnapshot() {
                isMeshing = true
                let gen = scanGeneration
                meshQueue.async {
                    let mesh = TSDFMesher.extractMesh(from: snap, minWeight: 12, smoothPasses: 1, cellMap: &self.meshCellMap)
                    let geo = TSDFMesher.makeSceneGeometry(mesh, flip: { self.flip($0) }, alpha: 0.90)
                    let triCount = mesh.indices.count / 3
                    DispatchQueue.main.async {
                        guard self.phase == .scanning else { return }
                        SCNTransaction.begin()
                        SCNTransaction.animationDuration = 0
                        if let geo { self.modelNode.geometry = geo }
                        SCNTransaction.commit()
                    }
                    self.queue.async {
                        if self.scanGeneration == gen {
                            self.lastMesh = mesh
                            self.liveTriCount = triCount
                        }
                        self.lastMeshFinishTime = CACurrentMediaTime()
                        self.isMeshing = false
                    }
                }
            }
        }

        var previewDotsUpdate: [SIMD2<Float>]? = nil
        if capturePreview {
            let maxPrev = (currentPhase == .scanning) ? 1800 : 2400
            var sub: [SIMD2<Float>] = []
            if previewRaw.count <= maxPrev {
                sub = mirrorNow ? previewRaw.map { SIMD2<Float>(1.0 - $0.x, $0.y) } : previewRaw
            } else {
                let step = max(2, previewRaw.count / maxPrev)
                sub.reserveCapacity(maxPrev + 64)
                for idx in stride(from: 0, to: previewRaw.count, by: step) {
                    let pt = previewRaw[idx]
                    sub.append(mirrorNow ? SIMD2<Float>(1.0 - pt.x, pt.y) : pt)
                }
            }
            previewDotsUpdate = sub
        } else if recordingNow {
            previewDotsUpdate = []
        }

        var overlayDotsUpdate: [OverlayMarkerDot]? = nil
        if !shouldRunPhysicalMarkers {
            overlayDotsUpdate = []
        } else if detectMarkersThisFrame {
            let rawDots = physicalTracker.makeOverlayDots(from: detectedPhysical)
            overlayDotsUpdate = mirrorNow
                ? rawDots.map { OverlayMarkerDot(id: $0.id, x: 1.0 - $0.x, y: $0.y, radius: $0.radius, confirmed: $0.confirmed) }
                : rawDots
        }

        var yellowUpdate: [SIMD2<Float>] = (currentPhase == .scanning && hasFirstShotNow)
            ? projectWorldPointsToNorm(cachedYellowWorldPts, camPose: displayPose, fx: fxSigned, fy: fy, cx: cx, cy: cy, w: w, h: h)
            : []
        var redMemUpdate: [SIMD2<Float>] = (currentPhase == .scanning && hasFirstShotNow && canProject && shouldRunPhysicalMarkers)
            ? projectWorldPointsToNorm(cachedRedWorldPts, camPose: displayPose, fx: fxSigned, fy: fy, cx: cx, cy: cy, w: w, h: h)
            : []
        if mirrorNow {
            for i in 0..<yellowUpdate.count { yellowUpdate[i].x = 1.0 - yellowUpdate[i].x }
            for i in 0..<redMemUpdate.count { redMemUpdate[i].x = 1.0 - redMemUpdate[i].x }
        }

        fpsFrames += 1
        if now - fpsTime >= 1 {
            fps = Int((Double(fpsFrames)/(now-fpsTime)).rounded())
            fpsFrames = 0
            fpsTime = now
        }
        let orbitNote = activeLoop ? (orbit.closed ? " • Khớp đầu" : " • \(orbit.degrees)°") : ""
        var metrics = "\(fps) fps" + orbitNote
        if guardedScan, let videoBuffer {
            let width = CVPixelBufferGetWidth(videoBuffer)
            let height = CVPixelBufferGetHeight(videoBuffer)
            metrics += " • \(width)×\(height)"
        }
        let heat = gpuMesher?.showCoverage == true
        let frameCopy = frame
        let lockedCopy = trackingLockedNow
        let metricsCopy = metrics
        let firstShotCopy = hasFirstShotNow
        DispatchQueue.main.async {
            if let previewDotsUpdate {
                self.previewDots = previewDotsUpdate
            }
            if let overlayDotsUpdate {
                self.detectedOverlayMarkers = overlayDotsUpdate
            }
            self.yellowDots = yellowUpdate
            self.memorizedRedDots = redMemUpdate
            if self.phase == .scanning {
                if self.isTrackingLocked != lockedCopy { self.isTrackingLocked = lockedCopy }
                if self.hasStartedFirstShot != firstShotCopy { self.hasStartedFirstShot = firstShotCopy }
                if self.liveQuality != metricsCopy { self.liveQuality = metricsCopy }
                if guardedScan && recordingNow && !lockedCopy { self.isRecording = false }
                if (heat || guardedScan) && !lockedCopy { self.liveOverlayImage = nil }
                else if let gpuLiveImg, self.coverage == heat { self.liveOverlayImage = gpuLiveImg }
            }
            if frameCopy % 2 == 0 || self.phase == .scanning {
                if self.status != message { self.status = message }
            }
        }
    }

    private func predictedPose(qNow: simd_quatf?) -> simd_float4x4 {
        if activeObjectMode == .turntable {
            let dRot = Self.rotationAngle(lastDeltaPose, matrix_identity_float4x4)
            let dTrans = simd_length(SIMD3(lastDeltaPose.columns.3.x, lastDeltaPose.columns.3.y, lastDeltaPose.columns.3.z))
            if dRot < 0.22 && dTrans < 0.045 {
                return lastDeltaPose * pose
            }
            return pose
        }
        guard let q0 = lastQuat, let q1 = qNow, !icpCloud.isEmpty else { return pose }
        let rDevDelta = simd_float3x3(q0.inverse * q1)
        let cFromD = activeMirror45 ? vcamFromDevMirror45 : camFromDev
        let rCamDelta = cFromD * rDevDelta * cFromD.transpose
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

    private static func rotationAngle(_ a: simd_float4x4, _ b: simd_float4x4) -> Float {
        let t0: Float = a.columns.0.x * b.columns.0.x + a.columns.0.y * b.columns.0.y + a.columns.0.z * b.columns.0.z
        let t1: Float = a.columns.1.x * b.columns.1.x + a.columns.1.y * b.columns.1.y + a.columns.1.z * b.columns.1.z
        let t2: Float = a.columns.2.x * b.columns.2.x + a.columns.2.y * b.columns.2.y + a.columns.2.z * b.columns.2.z
        return acos(max(Float(-1), min(Float(1), ((t0 + t1 + t2) - 1.0) * 0.5)))
    }

    private func shouldCaptureRelocKeyframe(currentPose: simd_float4x4) -> Bool {
        if !hasLastRelocPose { return true }
        if Self.rotationAngle(currentPose, lastRelocPose) >= 0.14 { return true } // ~8°
        let p0 = SIMD3<Float>(lastRelocPose.columns.3.x, lastRelocPose.columns.3.y, lastRelocPose.columns.3.z)
        let p1 = SIMD3<Float>(currentPose.columns.3.x, currentPose.columns.3.y, currentPose.columns.3.z)
        return simd_distance(p0, p1) >= 0.030 // 3 cm
    }

    private func scheduleRelocUpdate(visualFrame: VisualDepthFrame, pose: simd_float4x4, attitude: simd_quatf?, gen: Int) {
        isRelocBusy = true
        relocQueue.async { [weak self] in
            guard let self else { return }
            self.relocalizer.updateKeyframe(frame: visualFrame, pose: pose, attitude: attitude)
            let count = self.relocalizer.lockedCount
            let kfCount = self.relocalizer.keyframeCount
            let bCount = self.relocalizer.branchCount
            let updatedPts = self.relocalizer.consumeMarkerPositionsIfChanged()
            self.queue.async {
                if self.scanGeneration == gen {
                    self.lockedMarkerCount = count
                    self.storedKeyframeCount = kfCount
                    self.storedBranchCount = bCount
                    if let updatedPts {
                        self.cachedYellowWorldPts = updatedPts
                    }
                }
                self.isRelocBusy = false
            }
        }
    }

    private func scheduleRelocSearch(visualFrame: VisualDepthFrame, attitude: simd_quatf?, gen: Int) {
        let useGyroPrior = (activeObjectMode != .turntable)
        let cFromD = activeMirror45 ? vcamFromDevMirror45 : camFromDev
        isRelocBusy = true
        relocQueue.async { [weak self] in
            guard let self else { return }
            let cands = self.relocalizer.estimatePoses(
                from: visualFrame,
                currentAttitude: attitude,
                useGyroPrior: useGyroPrior,
                cFromD: cFromD
            )
            self.queue.async {
                if self.scanGeneration == gen && self.currentPhase == .scanning {
                    self.pendingRelocCandidates = cands
                }
                self.isRelocBusy = false
            }
        }
    }

    // Giải hệ 6x6 chuẩn hóa bằng phân rã trị riêng Jacobi, tự khóa hướng suy biến (vật đối xứng) về vị trí dự đoán
    private static func solveDegeneracyAware6x6(_ A: [Double], wideCapture: Bool = false) -> (dx: [Double], isDegenerate: Bool) {
        let scale: [Double] = [12.5, 12.5, 12.5, 1.0, 1.0, 1.0]
        var M = [Double](repeating: 0, count: 36)
        var V = [Double](repeating: 0, count: 36)
        var bNorm = [Double](repeating: 0, count: 6)

        for r in 0..<6 {
            bNorm[r] = A[r * 7 + 6] * scale[r]
            V[r * 6 + r] = 1.0
            for c in 0..<6 {
                M[r * 6 + c] = A[r * 7 + c] * scale[r] * scale[c]
            }
        }

        for _ in 0..<15 {
            var changed = false
            for p in 0..<5 {
                for q in (p + 1)..<6 {
                    let mpq = M[p * 6 + q]
                    if abs(mpq) <= 1e-12 { continue }
                    changed = true
                    let mpp = M[p * 6 + p]
                    let mqq = M[q * 6 + q]
                    let tau = (mqq - mpp) / (2.0 * mpq)
                    let t: Double = (tau >= 0)
                        ? (1.0 / (tau + sqrt(1.0 + tau * tau)))
                        : (-1.0 / (-tau + sqrt(1.0 + tau * tau)))
                    let c = 1.0 / sqrt(1.0 + t * t)
                    let s = t * c

                    M[p * 6 + p] = mpp - t * mpq
                    M[q * 6 + q] = mqq + t * mpq
                    M[p * 6 + q] = 0
                    M[q * 6 + p] = 0

                    for r in 0..<6 where r != p && r != q {
                        let mrp = M[r * 6 + p]
                        let mrq = M[r * 6 + q]
                        M[r * 6 + p] = c * mrp - s * mrq
                        M[p * 6 + r] = M[r * 6 + p]
                        M[r * 6 + q] = s * mrp + c * mrq
                        M[q * 6 + r] = M[r * 6 + q]
                    }

                    for r in 0..<6 {
                        let vrp = V[r * 6 + p]
                        let vrq = V[r * 6 + q]
                        V[r * 6 + p] = c * vrp - s * vrq
                        V[r * 6 + q] = s * vrp + c * vrq
                    }
                }
            }
            if !changed { break }
        }

        var lamMax = 0.0
        var lamMin = Double.greatestFiniteMagnitude
        for k in 0..<6 {
            let lam = M[k * 6 + k]
            if lam > lamMax { lamMax = lam }
            if lam < lamMin { lamMin = lam }
        }
        guard lamMax > 1e-12 else { return ([0, 0, 0, 0, 0, 0], true) }

        let isDegenerate = lamMin < 0.018 * lamMax
        let dampThresh = (wideCapture ? 0.004 : 0.022) * lamMax
        let dampSigma = (wideCapture ? 0.04 : 0.12) * lamMax

        var alpha = [Double](repeating: 0, count: 6)
        for k in 0..<6 {
            let lam = max(0.0, M[k * 6 + k])
            var coeff = 0.0
            for r in 0..<6 { coeff += V[r * 6 + k] * bNorm[r] }
            let invLam: Double
            if lam < dampThresh {
                invLam = lam / (lam * lam + dampSigma * dampSigma)
            } else {
                invLam = 1.0 / (lam + 1e-6)
            }
            alpha[k] = coeff * invLam
        }

        var dx = [Double](repeating: 0, count: 6)
        for r in 0..<6 {
            var sum = 0.0
            for k in 0..<6 { sum += V[r * 6 + k] * alpha[k] }
            dx[r] = sum * scale[r]
        }
        return (dx, isDegenerate)
    }

    // ICP point-to-plane Frame-to-Model TSDF Raycast (có fallback icpCloud khi khởi tạo / wideCapture)
    private func loopPose(_ estimate: simd_float4x4, samples: [Sample], fx: Float, fy: Float,
                          cx: Float, cy: Float, w: Int, h: Int, hi: Float) -> simd_float4x4 {
        guard activeLoop, !anchor.isEmpty else { return estimate }
        guard orbit.observe(estimate), frame % 2 == 0 else { return estimate }
        // Fit against immutable first-view points. Using the live volume here
        // would compare the current pose against its own accumulated drift.
        guard let fit = align(samples, initPose: estimate, fx: fx, fy: fy, cx: cx, cy: cy,
                              w: w, h: h, maxDepth: hi, roiX0: 0, roiX1: w-1, roiY0: 0, roiY1: h-1,
                              useAnchor: true) else {
            orbit.reject()
            return estimate
        }
        guard let corrected = orbit.confirm(current: estimate, fit: fit.pose, frame: frame,
                                             pivot: pivot, rms: fit.rms, ratio: fit.inlierRatio,
                                             count: fit.count, degenerate: fit.isDegenerate) else { return estimate }
        // A locked external reference takes precedence over geometry.
        return activeMarkerMapLocked ? estimate : corrected
    }

    private func align(_ samples: [Sample], initPose: simd_float4x4,
                       fx: Float, fy: Float, cx: Float, cy: Float, w: Int, h: Int,
                       maxDepth: Float,
                       roiX0: Int, roiX1: Int, roiY0: Int, roiY1: Int,
                       wideCapture: Bool = false, useAnchor: Bool = false) -> (rms: Float, pose: simd_float4x4, inlierRatio: Float, overlapRatio: Float, count: Int, isDegenerate: Bool)? {
        let gw = w / 4, gh = h / 4
        var ref = [Sample?](repeating: nil, count: gw * gh)
        var zbuf = [Float](repeating: .greatestFiniteMagnitude, count: gw * gh)

        var worldToReference = initPose.inverse
        func projectRef(using camPose: simd_float4x4) {
            worldToReference = camPose.inverse
            let hits: Int
            let rX0 = wideCapture ? 0 : roiX0
            let rX1 = wideCapture ? (w - 1) : roiX1
            let rY0 = wideCapture ? 0 : roiY0
            let rY1 = wideCapture ? (h - 1) : roiY1
            if useAnchor {
                hits = 0
            } else if let gpu = gpuMesher {
                hits = gpu.raycastForICP(camPose: camPose, fx: fx, fy: fy, cx: cx, cy: cy,
                                         gw: gw, gh: gh, minDepth: 0.08, maxDepth: maxDepth + 0.08,
                                         roiX0: rX0, roiX1: rX1, roiY0: rY0, roiY1: rY1,
                                         outRef: &ref)
            } else {
                hits = fallbackMesher.raycast(camPose: camPose, fx: fx, fy: fy, cx: cx, cy: cy,
                                              gw: gw, gh: gh, minDepth: 0.08, maxDepth: maxDepth + 0.08,
                                              outRef: &ref)
            }
            if hits >= 120 { return }
            for i in 0..<ref.count { ref[i] = nil; zbuf[i] = .greatestFiniteMagnitude }
            let toCam = camPose.inverse
            let camPos = SIMD3<Float>(camPose.columns.3.x, camPose.columns.3.y, camPose.columns.3.z)
            for m in (useAnchor ? anchor : icpCloud) {
                if simd_dot(camPos - m.p, m.n) <= 0 { continue }
                let q = toCam * SIMD4(m.p, 1)
                guard q.z > 0.04 else { continue }
                let u = Int((q.x * fx / q.z + cx) / 4), v = Int((q.y * fy / q.z + cy) / 4)
                guard u >= 0 && v >= 0 && u < gw && v < gh else { continue }
                let i = v * gw + u
                if q.z < zbuf[i] { zbuf[i] = q.z; ref[i] = m }
            }
        }

        var t = initPose
        var rms: Float = 1
        var count = 0
        var overlapCount = 0
        var finalDegenerate = false
        let totalIters = wideCapture ? 10 : 8
        let checkedCount = max(1, (samples.count + 3) / 4)
        let minPairs = wideCapture ? min(110, max(55, checkedCount / 8)) : min(100, max(60, checkedCount / 4))
        let maxRms: Float = wideCapture ? 0.0022 : 0.003

        var A = [Double](repeating: 0, count: 42)
        var J = [Double](repeating: 0, count: 6)
        var pairs: [(SIMD3<Float>, Sample)] = []
        pairs.reserveCapacity(checkedCount + 1)

        for iter in 0...totalIters {
            if wideCapture {
                if iter == 0 || iter == 3 || iter == 6 { projectRef(using: t) }
            } else if iter == 0 {
                projectRef(using: t)
            }
            let maxDist: Float = useAnchor ? (iter < 3 ? 0.010 : 0.0045) : wideCapture
                ? (iter < 4 ? 0.045 : 0.012)
                : (iter < 3 ? 0.045 : 0.012)
            var center = SIMD3<Float>()
            overlapCount = 0
            pairs.removeAll(keepingCapacity: true)
            for j in stride(from: 0, to: samples.count, by: 4) {
                let q4 = t * SIMD4(samples[j].p, 1), n4 = t * SIMD4(samples[j].n, 0)
                let q = SIMD3(q4.x, q4.y, q4.z)
                let qc = worldToReference * SIMD4(q, 1)
                guard qc.z > 0.04 else { continue }
                let u = Int((qc.x * fx / qc.z + cx) / 4), v = Int((qc.y * fy / qc.z + cy) / 4)
                guard u >= 0 && v >= 0 && u < gw && v < gh else { continue }
                guard let m = ref[v * gw + u] else { continue }
                overlapCount += 1
                guard simd_distance(q, m.p) < maxDist,
                      simd_dot(SIMD3(n4.x, n4.y, n4.z), m.n) > 0.65 else { continue }
                pairs.append((q, m))
                center += q
            }
            count = pairs.count
            guard count > minPairs else { return nil }
            center /= Float(count)

            for idx in 0..<42 { A[idx] = 0 }
            var err: Double = 0
            for (q, m) in pairs {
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
            }
            for a in 0..<6 {
                for b in 0..<a { A[a * 7 + b] = A[b * 7 + a] }
            }
            rms = Float((err / Double(count)).squareRoot())
            if iter == totalIters { break } // Score the final pose without another update.
            let sol = Self.solveDegeneracyAware6x6(A, wideCapture: wideCapture)
            finalDegenerate = sol.isDegenerate
            let rot = SIMD3(Float(sol.dx[0]), Float(sol.dx[1]), Float(sol.dx[2]))
            let angle = simd_length(rot)
            let q = angle > 1e-7 ? simd_quatf(angle: angle, axis: rot / angle) : simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
            var d = simd_float4x4(q)
            d.columns.3 = SIMD4(center - q.act(center) + SIMD3(Float(sol.dx[3]), Float(sol.dx[4]), Float(sol.dx[5])), 1)
            t = d * t
        }
        guard rms < maxRms else { return nil }
        let inlierRatio = Float(count) / Float(checkedCount)
        let overlapRatio = overlapCount > 0 ? Float(count) / Float(overlapCount) : 0
        return (rms, t, inlierRatio, overlapRatio, count, finalDegenerate)
    }

    private func fuse(_ samples: [Sample]) {
        if icpCloud.count < maxICPPoints {
            for s in samples {
                if icpCloud.count >= maxICPPoints { break }
                let p4 = pose * SIMD4(s.p, 1)
                let p = SIMD3(p4.x, p4.y, p4.z)
                let ik = SIMD3<Int32>(Int32(floor(p.x * 250)), Int32(floor(p.y * 250)), Int32(floor(p.z * 250)))
                if icpKeys.insert(ik).inserted {
                    let n4 = pose * SIMD4(s.n, 0)
                    let n = SIMD3(n4.x, n4.y, n4.z)
                    icpCloud.append(Sample(p: p, n: n))
                    icpSum += p
                }
            }
        }
    }

    private func flip(_ p: SIMD3<Float>) -> SIMD3<Float> { SIMD3(p.x, -p.y, -p.z) }

    private func ensureFinalMeshForExport() {
        guard lastMesh.vertices.isEmpty else { return }
        if let gpu = gpuMesher {
            let m = gpu.extractFinalMeshDirect(minWeight: 12, smoothPasses: 2)
            if !m.vertices.isEmpty {
                lastMesh = TSDFMesher.removeSmallIslands(m)
            }
        } else if let dSnap = fallbackMesher.makeSnapshot() {
            lastMesh = TSDFMesher.removeSmallIslands(TSDFMesher.extractMesh(from: dSnap, minWeight: 12, smoothPasses: 2))
        }
    }

    private func write(_ f: Format, name: String, silent: Bool = false) {
        ensureFinalMeshForExport()
        do {
            let url = try ScanExportHelper.exportMesh(lastMesh, format: f, baseName: name)
            if !silent {
                let isMesh = (f == .stl || f == .obj)
                let msg = isMesh ? "Đã lưu \(lastMesh.indices.count / 3) mặt" : "Đã lưu \(lastMesh.vertices.count) điểm"
                DispatchQueue.main.async {
                    self.file = url
                    self.shareItem = ExportedShareItem(url: url)
                    self.status = msg
                }
            }
        } catch {
            if !silent {
                DispatchQueue.main.async {
                    self.status = error.localizedDescription
                }
            }
        }
    }
}