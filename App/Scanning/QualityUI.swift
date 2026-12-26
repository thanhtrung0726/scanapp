import SwiftUI

struct QualitySettings: View {
    @ObservedObject var scanner: Scanner
    @Environment(\.dismiss) private var dismiss
    @State private var gauge = ""
    @State private var values = ["","",""]

    private func number(_ s: String) -> Double {
        Double(s.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")) ?? 0
    }

    private var factor: Float? {
        ScanQuality.scale(reference: number(gauge), readings: values.map(number))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Theo dõi và dựng lưới") {
                    Toggle("Giữ mép • Metal", isOn: $scanner.protectEdges).disabled(!scanner.hasMetal)
                    Toggle("Độ phủ khi quét • Metal", isOn: $scanner.coverage).disabled(!scanner.hasMetal)
                    Toggle("Khép vòng 360°", isOn: $scanner.enableLoop)
                    Text("Quét quanh vật theo một vòng ngang. Khi trở về vùng đầu có nhiều chi tiết, lia chậm để kiểm tra khớp. Mốc vật lý đã khóa được ưu tiên.")
                        .font(.caption)
                    if !scanner.hasMetal { Text("Đang chạy CPU 1,5 mm. Độ phủ và lọc mép Metal không khả dụng.") }
                }
                Section("Hiệu chuẩn tỷ lệ TrueDepth") {
                    Text("\(scanner.scaleMode.shortLabel) • \(scanner.mirror45 ? "Gương" : "Trực tiếp")")
                    Text(String(format: "Hệ số lưu %.6f", scanner.savedScale))
                    Toggle("Áp dụng cho lần quét mới", isOn: $scanner.applyScale)
                        .disabled(scanner.savedScale == 1)
                    Text("Tắt áp dụng. Quét 3 lần cùng vật chuẩn 20–1.000 mm, cùng chế độ và khoảng cách. Dùng Hình & Đo đo cùng kích thước trên mỗi mesh gốc. Không dùng Scale thật khi lấy số đo.")
                    Group {
                        TextField("Kích thước chuẩn (mm)", text: $gauge)
                        ForEach(0..<3, id: \.self) { i in
                            TextField("Lần đo \(i+1) (mm)", text: $values[i])
                        }
                    }.keyboardType(.decimalPad)
                    if let factor {
                        Text(String(format: "Tỷ lệ mới %.6f  (%+.3f%%)", factor,(factor-1)*100))
                        Button("Lưu và áp dụng") {
                            scanner.setScale(factor)
                            dismiss()
                        }.disabled(scanner.applyScale && scanner.savedScale != 1)
                    } else {
                        Text("Chấp nhận độ trải tối đa 1% trung vị và mức bù ±5%. Nếu vượt, kiểm tra lại cách đo và độ bám.")
                            .font(.caption)
                    }
                    Button("Xóa hệ số của cấu hình này", role: .destructive) {
                        scanner.setScale(1)
                    }.disabled(scanner.savedScale == 1)
                    Text("Hệ số nhân đồng đều độ sâu trước khi dựng hình. Không thay thông số ống kính. Dùng một kích thước khác để kiểm chứng.")
                        .font(.caption)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Chất lượng quét")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Đóng") { dismiss() } }
        }
    }
}
