import SwiftUI
import simd

struct SectionWorkshop: View {
    let mesh: MeshData
    let primitives: [CADPrimitive]
    @Environment(\.dismiss) private var dismiss
    @State private var planeID: UUID?
    @State private var offset: Double = 0
    @State private var section: ScanSection?
    @State private var picked = Set<UUID>()
    @State private var share: ExportedShareItem?
    @State private var busy = false
    @State private var error = ""

    private var planes: [CADPrimitive] { primitives.filter { $0.kind == .plane } }

    var body: some View {
        NavigationStack {
            Form {
                if planes.isEmpty {
                    Text("Hãy lưu một khung Phẳng trong Chọn & Fit để đặt mặt cắt.")
                } else {
                    Section("Mặt chuẩn") {
                        Picker("Mặt", selection: $planeID) {
                            ForEach(planes) { p in Text(p.name).tag(Optional(p.id)) }
                        }.onChange(of: planeID) { _ in section = nil }
                        Text(String(format: "Dịch theo pháp tuyến %+.2f mm", offset))
                        Slider(value: $offset, in: -100...100, step: 0.25)
                            .onChange(of: offset) { _ in section = nil }
                        Button("Tạo mặt cắt") { calculate() }
                    }
                    if let result = section { results(result) }
                }
                Section("Dựng tiếp trên máy tính") {
                    Button("Xuất mesh STL (mm)") { export(nil) }
                    Text("Mở STL trong ScanRuler để dựng khối, cắt theo bề mặt quét hoặc bo cạnh. Ứng dụng không tự gửi dữ liệu.")
                    Link("Mở dự án ScanRuler", destination: URL(string: "https://github.com/CNCKitchen/ScanRuler")!)
                }
                if !error.isEmpty { Text(error).foregroundStyle(.red) }
            }
            .disabled(busy)
            .overlay { if busy { ProgressView() } }
            .navigationTitle("Mặt cắt & PCD")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Đóng") { dismiss() } }
            .onAppear { if planeID == nil { planeID = planes.first?.id } }
            .sheet(item: $share) { item in ActivityShareSheet(url: item.url) }
        }
    }

    @ViewBuilder private func results(_ result: ScanSection) -> some View {
        let selected = result.holes.filter { picked.contains($0.id) }
        let pitch = PitchCircle.fit(selected.map(\.center))
        Section("Mặt cắt • \(result.lines.count) đoạn") {
            if result.lines.isEmpty {
                Text("Không giao với lưới. Thử dịch mặt chuẩn vào trong vật.")
            } else {
                SectionDrawing(lines: result.lines, holes: selected, pitch: pitch)
                    .frame(height: 205)
            }
            Button("Xuất DXF (mm)") { export(result) }
                .disabled(result.lines.isEmpty && selected.isEmpty)
        }
        Section("Vòng chia lỗ • PCD") {
            Text("Chọn từ 3 trụ của cùng vòng chia. Màu cam là hình chiếu tham chiếu của các trụ lệch pháp tuyến tối đa 5°, kể cả khi phải kéo dài trục.")
                .font(.caption)
            ForEach(result.holes) { h in
                Toggle(String(format: "%@  Ø%.2f  (%.2f, %.2f)", h.name, h.radius*2, h.center.x, h.center.y),
                       isOn: Binding(get: { picked.contains(h.id) }, set: { on in
                    if on { picked.insert(h.id) } else { picked.remove(h.id) }
                }))
            }
            if let p = pitch {
                Button("Xuất tọa độ lỗ CSV • dựng mặt bích") { export(result, csv: true) }
                Text(String(format: "PCD Ø%.3f mm • RMS %.3f mm\nTâm (%.3f, %.3f) mm", p.radius*2, p.rms, p.center.x, p.center.y))
                    .foregroundStyle(.teal)
                if selected.count == 3 { Text("Ba tâm luôn xác định một đường tròn. Cần thêm tâm để kiểm tra sai lệch.").font(.caption) }
            } else if selected.count >= 3 {
                Text("Các tâm trùng hoặc gần thẳng hàng.").foregroundStyle(.orange)
            }
        }
    }

    private func calculate() {
        guard let plane = planes.first(where: { $0.id == planeID }) else { return }
        let d = Float(offset), input = mesh, features = primitives
        busy = true; error = ""
        Task {
            let output = await Task.detached(priority: .userInitiated) {
                ScanSection.slice(input, plane: plane, offsetMM: d, features: features)
            }.value
            section = output
            picked.formIntersection(output.holes.map(\.id))
            busy = false
        }
    }

    private func export(_ result: ScanSection?, csv: Bool = false) {
        let input = mesh, ids = picked
        busy = true; error = ""
        Task {
            defer { busy = false }
            do {
                let url = try await Task.detached(priority: .userInitiated) { () throws -> URL in
                    guard let result else {
                        return try ScanExportHelper.exportMesh(input, format: .stl, baseName: "_gpt_Scan")
                    }
                    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    let file = dir.appendingPathComponent(csv ? "_gpt_PCD.csv" : "_gpt_Section.dxf")
                    let text = csv ? result.coordinates(selected: ids) : result.dxf(selected: ids)
                    guard let text else { throw ScanExportError.emptyPoints }
                    try text.write(to: file, atomically: true, encoding: .utf8)
                    return file
                }.value
                share = ExportedShareItem(url: url)
            } catch { self.error = error.localizedDescription }
        }
    }
}

private struct SectionDrawing: View {
    let lines: [SIMD4<Float>]
    let holes: [ScanSection.Hole]
    let pitch: PitchCircle?

    var body: some View {
        Canvas { context, size in
            var bounds = CGRect.null
            var path = Path()
            for l in lines {
                let a = CGPoint(x: CGFloat(l.x), y: CGFloat(l.y))
                let b = CGPoint(x: CGFloat(l.z), y: CGFloat(l.w))
                bounds = bounds.union(CGRect(origin: a, size: .zero)).union(CGRect(origin: b, size: .zero))
                path.move(to: a); path.addLine(to: b)
            }
            guard !bounds.isNull else { return }
            let scale = min(size.width / max(0.001,bounds.width), size.height / max(0.001,bounds.height)) * 0.9
            context.translateBy(x: size.width/2, y: size.height/2)
            context.scaleBy(x: scale, y: -scale)
            context.translateBy(x: -bounds.midX, y: -bounds.midY)
            context.stroke(path, with: .color(.primary), lineWidth: 1.4/scale)
            func ring(_ center: SIMD2<Float>, _ radius: Float) -> Path {
                let r = CGFloat(radius)
                return Path(ellipseIn: CGRect(x: CGFloat(center.x)-r, y: CGFloat(center.y)-r, width: 2*r, height: 2*r))
            }
            for h in holes { context.stroke(ring(h.center,h.radius), with: .color(.orange), lineWidth: 1.5/scale) }
            if let p = pitch {
                context.stroke(ring(p.center,p.radius), with: .color(.teal), style: StrokeStyle(lineWidth: 1.5/scale, dash: [5/scale,3/scale]))
            }
        }.clipped()
    }
}
