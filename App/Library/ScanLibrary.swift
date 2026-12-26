import Foundation
import SwiftUI
import SceneKit
import UIKit
import simd

struct SavedScanRecord: Identifiable, Codable, Equatable {
    let id: String
    var name: String
    let createdAt: Date
    let vertexCount: Int
    let triangleCount: Int
    let modeSummary: String
    let fileSizeBytes: Int64
}

struct ExportedShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

struct ActivityShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

enum ScanExportError: LocalizedError {
    case emptyMesh
    case emptyPoints

    var errorDescription: String? {
        switch self {
        case .emptyMesh: return "Chưa có mesh để xuất"
        case .emptyPoints: return "Chưa có điểm để xuất"
        }
    }
}

enum ScanExportHelper {
    static func sanitizeFileName(_ raw: String) -> String {
        let invalid = CharacterSet(charactersIn: "\\/:*?\"<>|\n\r\t")
        let cleaned = raw.components(separatedBy: invalid).joined(separator: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "scan_\(Int(Date().timeIntervalSince1970))" : cleaned
    }

    static func exportMesh(_ mesh: MeshData, format: Format, baseName: String) throws -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let outDir = docs.appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let safeName = sanitizeFileName(baseName)
        let stamp = Int(Date().timeIntervalSince1970)

        if format == .stl || format == .obj {
            guard !mesh.indices.isEmpty else { throw ScanExportError.emptyMesh }
            let ext = (format == .stl) ? "stl" : "obj"
            let data = (format == .stl) ? TSDFMesher.encodeSTL(mesh) : TSDFMesher.encodeOBJ(mesh)
            let url = outDir.appendingPathComponent("\(safeName)_\(stamp).\(ext)")
            try data.write(to: url, options: .atomic)
            return url
        }

        let vCount = mesh.vertices.count
        guard vCount > 0 else { throw ScanExportError.emptyPoints }

        let ext: String
        switch format {
        case .plyBinary, .plyText: ext = "ply"
        case .xyz: ext = "xyz"
        case .asc: ext = "asc"
        case .stl, .obj: ext = "obj"
        }

        var data = Data()
        if ext == "ply" {
            let kind = (format == .plyBinary) ? "binary_little_endian" : "ascii"
            let props = ["x", "y", "z", "nx", "ny", "nz"].map { "property float \($0)\n" }.joined()
            data.append(Data("ply\nformat \(kind) 1.0\nelement vertex \(vCount)\n\(props)end_header\n".utf8))
        }

        var text = ""
        if format != .plyBinary {
            text.reserveCapacity(vCount * 48)
        }
        for i in 0..<vCount {
            let p = mesh.vertices[i] * 1000.0
            let rawN = (i < mesh.normals.count) ? mesh.normals[i] : SIMD3<Float>(0, 0, 1)
            let nLen = simd_length(rawN)
            let n = nLen > 1e-6 ? (rawN / nLen) : SIMD3<Float>(0, 0, 1)
            if format == .plyBinary {
                for var v in [p.x, p.y, p.z, n.x, n.y, n.z] {
                    withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
                }
            } else if format == .plyText {
                text += "\(p.x) \(p.y) \(p.z) \(n.x) \(n.y) \(n.z)\n"
            } else {
                text += "\(p.x) \(p.y) \(p.z)\n"
            }
        }
        if !text.isEmpty {
            data.append(Data(text.utf8))
        }

        let url = outDir.appendingPathComponent("\(safeName)_\(stamp).\(ext)")
        try data.write(to: url, options: .atomic)
        return url
    }
}

private enum BinaryS3DCodec {
    // Header: 4 bytes "S3D1" + UInt32 vertexCount (LE) + UInt32 indexCount (LE)
    private static let magic: [UInt8] = [0x53, 0x33, 0x44, 0x31]
    private static let headerSize = 12

    static func encode(_ mesh: MeshData) throws -> Data {
        let vCount = mesh.vertices.count
        let iCount = mesh.indices.count
        let totalBytes = headerSize + vCount * 24 + iCount * 4
        var data = Data(capacity: totalBytes)

        // S3D2 keeps the geometry layout, followed by a JSON array of CAD features.
        data.append(contentsOf: mesh.primitives.isEmpty ? magic : [0x53, 0x33, 0x44, 0x32])
        var vcLE = UInt32(vCount).littleEndian
        var icLE = UInt32(iCount).littleEndian
        withUnsafeBytes(of: &vcLE) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &icLE) { data.append(contentsOf: $0) }

        var vBuf = [Float](repeating: 0, count: vCount * 3)
        var nBuf = [Float](repeating: 0, count: vCount * 3)
        for i in 0..<vCount {
            let p = mesh.vertices[i]
            let n = (i < mesh.normals.count) ? mesh.normals[i] : SIMD3<Float>(0, 0, 1)
            let base = i * 3
            vBuf[base] = p.x; vBuf[base + 1] = p.y; vBuf[base + 2] = p.z
            nBuf[base] = n.x; nBuf[base + 1] = n.y; nBuf[base + 2] = n.z
        }
        vBuf.withUnsafeBytes { data.append(contentsOf: $0) }
        nBuf.withUnsafeBytes { data.append(contentsOf: $0) }
        mesh.indices.withUnsafeBytes { data.append(contentsOf: $0) }
        if !mesh.primitives.isEmpty { data.append(try JSONEncoder().encode(mesh.primitives)) }
        return data
    }

    static func decode(_ data: Data) -> MeshData? {
        guard data.count >= headerSize else { return nil }
        let hdr = [UInt8](data.prefix(headerSize))
        guard hdr[0] == magic[0], hdr[1] == magic[1], hdr[2] == magic[2], (hdr[3] == magic[3] || hdr[3] == 0x32) else {
            return nil
        }

        let vCount = Int(UInt32(hdr[4]) | (UInt32(hdr[5]) << 8) | (UInt32(hdr[6]) << 16) | (UInt32(hdr[7]) << 24))
        let iCount = Int(UInt32(hdr[8]) | (UInt32(hdr[9]) << 8) | (UInt32(hdr[10]) << 16) | (UInt32(hdr[11]) << 24))
        let expected = headerSize + vCount * 24 + iCount * 4
        guard iCount % 3 == 0, data.count >= expected else { return nil }
        let primitives: [CADPrimitive]
        if hdr[3] == 0x32 {
            guard let list = try? JSONDecoder().decode([CADPrimitive].self, from: Data(data.dropFirst(expected))) else { return nil }
            primitives = list
        } else {
            guard data.count == expected else { return nil }
            primitives = []
        }

        var vertices = [SIMD3<Float>]()
        vertices.reserveCapacity(vCount)
        var normals = [SIMD3<Float>]()
        normals.reserveCapacity(vCount)
        var indices = [Int32](repeating: 0, count: iCount)

        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            let vPtr = base.advanced(by: headerSize).assumingMemoryBound(to: Float.self)
            for i in 0..<vCount {
                let o = i * 3
                vertices.append(SIMD3<Float>(vPtr[o], vPtr[o + 1], vPtr[o + 2]))
            }
            let nOffset = headerSize + vCount * 12
            let nPtr = base.advanced(by: nOffset).assumingMemoryBound(to: Float.self)
            for i in 0..<vCount {
                let o = i * 3
                normals.append(SIMD3<Float>(nPtr[o], nPtr[o + 1], nPtr[o + 2]))
            }
            if iCount > 0 {
                let iOffset = headerSize + vCount * 24
                indices.withUnsafeMutableBytes { dst in
                    if let dstBase = dst.baseAddress {
                        memcpy(dstBase, base.advanced(by: iOffset), iCount * 4)
                    }
                }
            }
        }
        guard indices.allSatisfy({ $0 >= 0 && Int($0) < vCount }),
              vertices.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }) else { return nil }
        return MeshData(vertices: vertices, normals: normals, indices: indices, primitives: primitives)
    }
}

@MainActor
final class ScanLibraryStore: ObservableObject {
    static let shared = ScanLibraryStore()

    @Published private(set) var records: [SavedScanRecord] = []

    private let ioQueue = DispatchQueue(label: "scan.library.io", qos: .userInitiated)
    private let libraryDir: URL
    private let indexURL: URL

    private static let nameFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "dd/MM HH:mm"
        return df
    }()

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        libraryDir = docs.appendingPathComponent("ScanLibrary", isDirectory: true)
        indexURL = libraryDir.appendingPathComponent("index.json")
        try? FileManager.default.createDirectory(at: libraryDir, withIntermediateDirectories: true)
        reload()
    }

    private func meshURL(for id: String) -> URL {
        libraryDir.appendingPathComponent("\(id).s3d")
    }

    func reload() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([SavedScanRecord].self, from: data) else {
            records = []
            return
        }
        let fm = FileManager.default
        let valid = decoded.filter { fm.fileExists(atPath: meshURL(for: $0.id).path) }
            .sorted { $0.createdAt > $1.createdAt }
        records = valid
        if valid.count != decoded.count {
            persistIndex(valid)
        }
    }

    @discardableResult
    private func persistIndex(_ list: [SavedScanRecord]) -> Bool {
        do {
            try JSONEncoder().encode(list).write(to: indexURL, options: .atomic)
            return true
        } catch { return false }
    }

    func saveScan(mesh: MeshData, modeSummary: String, customName: String? = nil, completion: ((SavedScanRecord?) -> Void)? = nil) {
        let vCount = mesh.vertices.count
        let triCount = mesh.indices.count / 3
        guard vCount > 0 else {
            completion?(nil)
            return
        }
        let id = UUID().uuidString
        let now = Date()
        let trimmedCustom = customName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = trimmedCustom.isEmpty ? "Scan \(Self.nameFormatter.string(from: now))" : trimmedCustom
        let url = meshURL(for: id)
        let dir = libraryDir

        ioQueue.async {
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let encoded = try BinaryS3DCodec.encode(mesh)
                try encoded.write(to: url, options: .atomic)
                let record = SavedScanRecord(
                    id: id,
                    name: name,
                    createdAt: now,
                    vertexCount: vCount,
                    triangleCount: triCount,
                    modeSummary: modeSummary,
                    fileSizeBytes: Int64(encoded.count)
                )
                Task { @MainActor in
                    let next = [record] + self.records
                    guard self.persistIndex(next) else { completion?(nil); return }
                    self.records = next
                    completion?(record)
                }
            } catch {
                Task { @MainActor in
                    completion?(nil)
                }
            }
        }
    }

    func updateScan(id: String, mesh: MeshData, completion: ((SavedScanRecord?) -> Void)? = nil) {
        let vCount = mesh.vertices.count
        let triCount = mesh.indices.count / 3
        guard vCount > 0, let existing = records.first(where: { $0.id == id }) else {
            completion?(nil)
            return
        }
        let url = meshURL(for: id)
        ioQueue.async {
            do {
                let encoded = try BinaryS3DCodec.encode(mesh)
                try encoded.write(to: url, options: .atomic)
                let updated = SavedScanRecord(
                    id: existing.id,
                    name: existing.name,
                    createdAt: existing.createdAt,
                    vertexCount: vCount,
                    triangleCount: triCount,
                    modeSummary: existing.modeSummary,
                    fileSizeBytes: Int64(encoded.count)
                )
                Task { @MainActor in
                    guard let idx = self.records.firstIndex(where: { $0.id == id }) else { completion?(nil); return }
                    self.records[idx] = updated
                    guard self.persistIndex(self.records) else { completion?(nil); return }
                    completion?(updated)
                }
            } catch {
                Task { @MainActor in
                    completion?(nil)
                }
            }
        }
    }

    func loadMesh(for record: SavedScanRecord, completion: @escaping (MeshData?) -> Void) {
        let url = meshURL(for: record.id)
        ioQueue.async {
            let mesh = (try? Data(contentsOf: url)).flatMap { BinaryS3DCodec.decode($0) }
            Task { @MainActor in
                completion(mesh)
            }
        }
    }

    func rename(id: String, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = records.firstIndex(where: { $0.id == id }) else { return }
        records[idx].name = trimmed
        persistIndex(records)
    }

    func delete(id: String) {
        try? FileManager.default.removeItem(at: meshURL(for: id))
        records.removeAll { $0.id == id }
        persistIndex(records)
    }

    func export(record: SavedScanRecord, format: Format, completion: @escaping (Result<URL, Error>) -> Void) {
        let url = meshURL(for: record.id)
        let baseName = record.name
        ioQueue.async {
            do {
                guard let data = try? Data(contentsOf: url),
                      let mesh = BinaryS3DCodec.decode(data) else {
                    throw ScanExportError.emptyMesh
                }
                let outURL = try ScanExportHelper.exportMesh(mesh, format: format, baseName: baseName)
                Task { @MainActor in
                    completion(.success(outURL))
                }
            } catch {
                Task { @MainActor in
                    completion(.failure(error))
                }
            }
        }
    }
}

fileprivate func formatByteSize(_ bytes: Int64) -> String {
    if bytes >= 1_048_576 {
        return String(format: "%.1f MB", Double(bytes) / 1_048_576.0)
    }
    return "\(max(1, bytes / 1024)) KB"
}

struct LocalLibraryView: View {
    @ObservedObject var store: ScanLibraryStore
    let onGoHome: () -> Void
    let onGoScan: () -> Void

    @State private var selectedRecord: SavedScanRecord?
    @State private var showMerge = false
    @State private var renameTarget: SavedScanRecord?
    @State private var renameText = ""
    @State private var deleteTarget: SavedScanRecord?

    private static let dateFmt: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "dd/MM/yyyy HH:mm"
        return df
    }()

    var body: some View {
        if showMerge {
            MeshMergeView(
                store: store,
                onClose: { showMerge = false },
                onMergedSaved: { rec in
                    showMerge = false
                    selectedRecord = rec
                }
            )
        } else if let rec = selectedRecord,
                  let liveRec = store.records.first(where: { $0.id == rec.id }) {
            SavedScanDetailView(
                record: liveRec,
                store: store,
                onBack: { selectedRecord = nil },
                onDeleted: { selectedRecord = nil },
                onSelectRecord: { nextRec in selectedRecord = nextRec }
            )
        } else {
            VStack(spacing: 0) {
                HStack {
                    Button(action: onGoHome) {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .font(.body.weight(.semibold))
                            Text("Home")
                        }
                    }
                    Spacer()
                    Text("Local (\(store.records.count))")
                        .font(.headline)
                    Spacer()
                    HStack(spacing: 12) {
                        Button {
                            showMerge = true
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "square.on.square.intersection.dashed")
                                Text("Ghép")
                                    .font(.subheadline.weight(.medium))
                            }
                        }
                        .disabled(store.records.count < 2)
                        .accessibilityLabel("Ghép nhiều bản quét")

                        Button(action: onGoScan) {
                            Image(systemName: "viewfinder")
                                .font(.body.weight(.semibold))
                        }
                        .accessibilityLabel("Quét mới")
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 10)
                .background(Color(.secondarySystemBackground))

                if store.records.isEmpty {
                    VStack(spacing: 16) {
                        Spacer()
                        Image(systemName: "cube.transparent")
                            .font(.system(size: 56))
                            .foregroundStyle(.secondary)
                        Text("Chưa có dữ liệu quét nào")
                            .font(.headline)
                        Text("Các bản quét sau khi bấm Hoàn tất sẽ tự động lưu tại đây.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 36)
                        Button("Bắt đầu quét ngay", action: onGoScan)
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                        Spacer()
                    }
                } else {
                    List {
                        ForEach(store.records) { rec in
                            Button {
                                selectedRecord = rec
                            } label: {
                                HStack(spacing: 12) {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 10)
                                            .fill(Color.green.opacity(0.16))
                                            .frame(width: 48, height: 48)
                                        Image(systemName: "cube.fill")
                                            .font(.title3)
                                            .foregroundStyle(.green)
                                    }
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(rec.name)
                                            .font(.body.weight(.semibold))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text("\(rec.triangleCount) mặt • \(rec.vertexCount) đỉnh • \(formatByteSize(rec.fileSizeBytes))")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                        Text("\(rec.modeSummary) • \(Self.dateFmt.string(from: rec.createdAt))")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.vertical, 2)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    deleteTarget = rec
                                } label: {
                                    Label("Xóa", systemImage: "trash")
                                }
                                Button {
                                    renameText = rec.name
                                    renameTarget = rec
                                } label: {
                                    Label("Đổi tên", systemImage: "pencil")
                                }
                                .tint(.blue)
                            }
                            .contextMenu {
                                Button {
                                    renameText = rec.name
                                    renameTarget = rec
                                } label: {
                                    Label("Đổi tên", systemImage: "pencil")
                                }
                                Button(role: .destructive) {
                                    deleteTarget = rec
                                } label: {
                                    Label("Xóa", systemImage: "trash")
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .alert("Đổi tên bản quét", isPresented: Binding(
                get: { renameTarget != nil },
                set: { if !$0 { renameTarget = nil } }
            )) {
                TextField("Tên mới", text: $renameText)
                Button("Lưu") {
                    if let target = renameTarget {
                        store.rename(id: target.id, newName: renameText)
                    }
                    renameTarget = nil
                }
                Button("Hủy", role: .cancel) { renameTarget = nil }
            }
            .alert("Xóa bản quét này?", isPresented: Binding(
                get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } }
            )) {
                Button("Xóa", role: .destructive) {
                    if let target = deleteTarget {
                        store.delete(id: target.id)
                    }
                    deleteTarget = nil
                }
                Button("Không", role: .cancel) { deleteTarget = nil }
            } message: {
                Text("File sẽ bị xóa vĩnh viễn khỏi máy.")
            }
        }
    }
}

struct SavedScanDetailView: View {
    let record: SavedScanRecord
    @ObservedObject var store: ScanLibraryStore
    let onBack: () -> Void
    let onDeleted: () -> Void
    let onSelectRecord: (SavedScanRecord) -> Void

    @State private var scene = SCNScene()
    @State private var inspectEye = SCNNode()
    @State private var loadedMesh: MeshData?
    @State private var showTrim = false
    @State private var showCADPrep = false
    @State private var isLoading = true
    @State private var loadError = false
    @State private var isExporting = false
    @State private var statusText = ""
    @State private var lastExportedURL: URL?
    @State private var shareItem: ExportedShareItem?
    @State private var showRename = false
    @State private var renameText = ""
    @State private var confirmDelete = false

    var body: some View {
        if showTrim, let mesh = loadedMesh {
            MeshTrimView(
                record: record,
                initialMesh: mesh,
                store: store,
                onDismiss: { showTrim = false },
                onSaved: { saved in
                    showTrim = false
                    if let saved {
                        if saved.id == record.id {
                            loadScene()
                            statusText = "Đã lưu bản cắt • \(saved.triangleCount) mặt"
                        } else {
                            onSelectRecord(saved)
                        }
                    }
                }
            )
        } else if showCADPrep, let mesh = loadedMesh {
            CADPrepView(
                record: record,
                initialMesh: mesh,
                store: store,
                onDismiss: { showCADPrep = false },
                onSaved: { saved in
                    showCADPrep = false
                    if let saved {
                        if saved.id == record.id {
                            loadScene()
                            statusText = "Đã lưu chuẩn CAD • \(saved.triangleCount) mặt"
                        } else {
                            onSelectRecord(saved)
                        }
                    }
                }
            )
        } else {
            detailContent
        }
    }

    private var detailContent: some View {
        VStack(spacing: 8) {
            HStack {
                Button(action: onBack) {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.body.weight(.semibold))
                        Text("Local")
                    }
                }
                Spacer()
                Text(record.name)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                Button {
                    renameText = record.name
                    showRename = true
                } label: {
                    Image(systemName: "pencil")
                }
                .accessibilityLabel("Đổi tên")
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(Color(.secondarySystemBackground))

            ZStack {
                Color.black
                if isLoading {
                    ProgressView("Đang mở mô hình...")
                        .tint(.white)
                        .foregroundStyle(.white)
                } else if loadError {
                    Text("Không thể đọc file mô hình")
                        .foregroundStyle(.secondary)
                } else {
                    SceneView(scene: scene, pointOfView: inspectEye, options: [.allowsCameraControl])
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

            Text(statusText.isEmpty
                 ? "\(record.triangleCount) mặt • \(record.vertexCount) đỉnh • \(formatByteSize(record.fileSizeBytes)) • \(record.modeSummary)"
                 : statusText)
                .font(.caption.monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .padding(.horizontal)

            HStack(spacing: 10) {
                Menu {
                    ForEach(Format.allCases, id: \.self) { f in
                        Button(f.rawValue) { runExport(f) }
                    }
                } label: {
                    if isExporting {
                        ProgressView().padding(.horizontal, 12)
                    } else {
                        Label("Xuất", systemImage: "square.and.arrow.up")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isLoading || loadError || isExporting)

                Button {
                    showTrim = true
                } label: {
                    Label("Sửa / Cắt", systemImage: "scissors")
                }
                .buttonStyle(.bordered)
                .disabled(loadedMesh == nil || isLoading || loadError || isExporting)

                Button {
                    showCADPrep = true
                } label: {
                    Label("Chuẩn CAD", systemImage: "ruler")
                }
                .buttonStyle(.bordered)
                .tint(.orange)
                .disabled(loadedMesh == nil || isLoading || loadError || isExporting)

                Button("Xóa", role: .destructive) {
                    confirmDelete = true
                }
                .buttonStyle(.bordered)
            }
            .padding(.horizontal)

            if let url = lastExportedURL {
                ShareLink("Gửi lại \(url.lastPathComponent)", item: url)
                    .font(.caption)
            }
        }
        .padding(.bottom, 8)
        .onAppear { loadScene() }
        .sheet(item: $shareItem) { item in
            ActivityShareSheet(url: item.url)
        }
        .alert("Đổi tên bản quét", isPresented: $showRename) {
            TextField("Tên mới", text: $renameText)
            Button("Lưu") { store.rename(id: record.id, newName: renameText) }
            Button("Hủy", role: .cancel) {}
        }
        .alert("Xóa bản quét này?", isPresented: $confirmDelete) {
            Button("Xóa", role: .destructive) {
                store.delete(id: record.id)
                onDeleted()
            }
            Button("Không", role: .cancel) {}
        } message: {
            Text("File sẽ bị xóa vĩnh viễn khỏi máy.")
        }
    }

    private func loadScene() {
        let newScene = SCNScene()
        newScene.background.contents = UIColor.clear

        let ambNode = SCNNode()
        let amb = SCNLight()
        amb.type = .ambient
        amb.intensity = 350
        ambNode.light = amb
        newScene.rootNode.addChildNode(ambNode)

        let topNode = SCNNode()
        let top = SCNLight()
        top.type = .directional
        top.intensity = 550
        topNode.light = top
        topNode.eulerAngles = SCNVector3(-0.6, 0.4, 0)
        newScene.rootNode.addChildNode(topNode)

        let eye = SCNNode()
        eye.camera = SCNCamera()
        eye.camera?.zNear = 0.01
        eye.camera?.zFar = 8.0
        let inspectLight = SCNLight()
        inspectLight.type = .directional
        inspectLight.intensity = 450
        eye.light = inspectLight
        eye.position = SCNVector3(0, 0, 0.35)
        newScene.rootNode.addChildNode(eye)

        scene = newScene
        inspectEye = eye
        isLoading = true
        loadError = false

        store.loadMesh(for: record) { mesh in
            guard let mesh, !mesh.vertices.isEmpty else {
                loadedMesh = nil
                isLoading = false
                loadError = true
                return
            }
            loadedMesh = mesh
            let flip: (SIMD3<Float>) -> SIMD3<Float> = { SIMD3<Float>($0.x, -$0.y, -$0.z) }
            var sum = SIMD3<Float>()
            for v in mesh.vertices { sum += flip(v) }
            let centerScn = sum / Float(mesh.vertices.count)
            var maxR2: Float = 0
            for v in mesh.vertices {
                let d = flip(v) - centerScn
                let r2 = simd_length_squared(d)
                if r2 > maxR2 { maxR2 = r2 }
            }
            let maxR = sqrt(maxR2)
            let eyeZ = max(0.32, min(3.5, maxR * 2.4))

            if let geo = TSDFMesher.makeSceneGeometry(mesh, flip: flip, offset: -centerScn, alpha: 1.0) {
                let node = SCNNode(geometry: geo)
                newScene.rootNode.addChildNode(node)
            }
            eye.position = SCNVector3(0, 0, eyeZ)
            isLoading = false
        }
    }

    private func runExport(_ format: Format) {
        isExporting = true
        statusText = "Đang xuất \(format.rawValue)..."
        store.export(record: record, format: format) { result in
            isExporting = false
            switch result {
            case .success(let url):
                lastExportedURL = url
                statusText = "Đã xuất \(url.lastPathComponent)"
                shareItem = ExportedShareItem(url: url)
            case .failure(let err):
                statusText = "Lỗi xuất: \(err.localizedDescription)"
            }
        }
    }
}
