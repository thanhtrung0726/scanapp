import SwiftUI
import SceneKit

struct ContactPartWorkshop: View {
    let mesh: MeshData
    let mask: [Bool]
    let plane: CADPrimitive
    @Environment(\.dismiss) private var dismiss
    @State private var height = 5.0
    @State private var gap = 0.0
    @State private var reverse = false
    @State private var part: MeshData?
    @State private var preview: (SCNScene, SCNNode)?
    @State private var share: ExportedShareItem?
    @State private var busy = false
    @State private var message = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Đùn vùng đã chọn đến mặt phẳng") {
                    Text("Đáy bám theo lưới gốc. Khe hở tính theo hướng đùn. Thử lắp trước khi in cả chi tiết.")
                        .font(.caption)
                    Toggle("Đảo hướng", isOn: $reverse)
                    Text(String(format: "Cao so với mặt chuẩn %.2f mm", height))
                    Slider(value: $height, in: 0.25...80, step: 0.25)
                    Text(String(format: "Khe hở %.2f mm", gap))
                    Slider(value: $gap, in: 0...3, step: 0.05)
                    Button("Dựng thử") { generate() }
                }
                if !message.isEmpty { Text(message).foregroundStyle(.orange) }
                if let preview, let part {
                    Section("Phôi riêng • \(part.indices.count / 3) tam giác") {
                        InteractiveSCNView(scene: preview.0, pointOfView: preview.1, allowCameraControl: true)
                            .frame(height: 230)
                        Button("Xuất phôi STL (mm)") { export(part) }
                    }
                }
            }
            .onChange(of: height) { _ in reset() }
            .onChange(of: gap) { _ in reset() }
            .onChange(of: reverse) { _ in reset() }
            .disabled(busy)
            .overlay { if busy { ProgressView() } }
            .navigationTitle("Phôi theo vết gãy")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Đóng") { dismiss() } }
            .sheet(item: $share) { item in ActivityShareSheet(url: item.url) }
        }
    }

    private func reset() { part = nil; preview = nil; message = "" }

    private func generate() {
        let input = mesh, selection = mask, ref = plane
        let h = Float(height), g = Float(gap), negative = reverse
        reset()
        busy = true
        Task {
            defer { busy = false }
            do {
                let output = try await Task.detached(priority: .userInitiated) {
                    try ContactPart.build(input, mask: selection, plane: ref, heightMM: h, gapMM: g, reverse: negative)
                }.value
                let bounds = computeBoundsCenterAndEyeZ(output.vertices)
                let camera = makeStudioScene(eyePosition: SCNVector3(0,0,bounds.eyeZ))
                let geometry = MeshTrimEngine.makeColoredGeometry(mesh: output, color: .systemOrange, flip: meshFlip, offset: -bounds.centerScn)
                camera.0.rootNode.addChildNode(SCNNode(geometry: geometry))
                part = output
                preview = camera
            } catch { message = error.localizedDescription }
        }
    }

    private func export(_ output: MeshData) {
        busy = true
        Task {
            defer { busy = false }
            do {
                let url = try await Task.detached(priority: .userInitiated) {
                    try ScanExportHelper.exportMesh(output, format: .stl, baseName: "_gpt_Contact")
                }.value
                share = ExportedShareItem(url: url)
            } catch { message = error.localizedDescription }
        }
    }
}
