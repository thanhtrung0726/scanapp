# Yêu Cầu & Lộ Trình Phát Triển Scan3D (TrueDepth iOS)

Mục tiêu cốt lõi: Ứng dụng quét 3D cho iPhone XS Max (camera TrueDepth) dùng cho thiết kế ngược (reverse engineering) vật thể 5–30 cm, ưu tiên **độ chính xác dưới 1 mm**, bề mặt **mịn như sáp đất nặn** (không áp texture màu), mượt mà khi quét trực tiếp.

---

## Nền Tảng Đang Dùng (Baseline `bb9e1f3` từ `efd34a0`)

- **Kiến trúc live-mesh**: Quét trực tiếp lên TSDF voxel và tái tạo lưới Surface Nets kết hợp làm mịn Taubin mượt như sáp.
- **Giao diện 3 trạng thái đơn giản**:
  1. `idle`: Camera + thanh chỉnh độ sâu vùng quét + nút Bắt đầu (hỗ trợ nút âm lượng +/-).
  2. `scanning`: Chỉ hiển thị nút Dừng (hỗ trợ nút âm lượng +/-) + mesh sáp xanh lá trực tiếp.
  3. `review`: Model view 3D + nút Xóa (có hộp thoại xác nhận Yes/No) + xuất STL / OBJ.
- **Phản hồi thực tế trên bản `bb9e1f3`**:
  - Cách quét thực dụng, giao diện ổn định, mesh mịn.
  - Còn nhược điểm: dễ mất bám khi quét lên ~400k điểm (`icpCloud` bị trần 45,000 mốc), độ chi tiết/mịn chưa đạt mức tốt nhất trên lượt quét dài, góc cạnh bị bo tròn, đôi khi nối nhầm các khe hở sát nhau.

---

## Giai Đoạn 1: Tối Ưu Lõi Quét & Độ Chính Xác (< 1 mm, Quy Tắc Hở 2 mm)

1. **Mở khóa bám không giới hạn điểm (Frustum Spatial-Block ICP)**:
   - Bỏ trần `maxICPPoints = 45,000`.
   - Chia không gian điểm neo `3 mm` thành các block `2.4 cm` (`icpBlocks`); mỗi frame chỉ chiếu các block nằm trong vùng nhìn camera và cùng hướng pháp tuyến (`dot(camFwd, n) < 0.25`), giúp quét hàng trăm nghìn đến hàng triệu điểm mà tốc độ ICP vẫn hằng định, không mất bám khi xoay lâu.
2. **Nâng độ phân giải TSDF lên `1.0 mm` (`256³`)**:
   - Lưới `256 × 256 × 256` tại `voxelSize = 1.0 mm` (khối quét `25.6 cm`), `truncFront = 4.5 mm`, `truncBack = 1.5 mm` (`< 2.0 mm` để không xuyên lấp khe hở phía sau bề mặt mỏng).
   - Live preview chạy ở độ phân giải `2.0 mm` (`downsample = 2`) để không lag máy; khi bấm Dừng sẽ trích xuất lưới đầy đủ `1.0 mm` + lọc bụi nổi (`removeFloatingDust`).
3. **Quy tắc khe hở ≥ 2.0 mm & giữ bề mặt sáp mịn**:
   - **Không nối khe hở ≥ 2.0 mm**: Kiểm tra độ dài cạnh từng tam giác khi trích xuất lưới; loại bỏ tam giác có cạnh lớn hơn ngưỡng (~`2.15 mm`), đồng thời giữ các chi tiết thật tách biệt (chỉ lọc cụm bụi nhỏ hơn `max(50, largest/30)` đỉnh).
   - **Keyframe gating + bảo vệ bề mặt đã hội tụ**: Chỉ tích hợp khung hình khi máy dịch chuyển đủ (`>= 0.014 rad` hoặc `>= 1.5 mm`) và `rms < 0.0019`; bảo vệ voxel có trọng số cao (`oldW >= 120`) trước tia quét xiên góc yếu để mặt đã mịn không bị rỗ lại.
   - **Làm mịn Taubin giữ cạnh (`smoothRidgePreserving`)**: 3 vòng lặp `+0.42 / -0.435` với trọng số góc nhị diện (`max(0.08, max(0, dot(na, nb))^3)`), giữ 100% đỉnh hàn liền (không tách tile/mảng) giúp bề mặt vẫn mịn như sáp nhưng giảm rõ hiện tượng bo góc.
   - **Lọc nhiễu trước khi tích hợp**: Siết bước nhảy cạnh `0.0040 m` (2 px), trung bình vi mô 4 lân cận đồng phẳng trong ngưỡng `1.6 mm`.

---

## Giai Đoạn 2: Công Cụ Hậu Kỳ 3D (Kiểu Creality / Elegoo) — *Triển khai sau khi test xong Giai đoạn 1*

Sau khi bấm Dừng ở chế độ `review`, bổ sung bộ công cụ chỉnh sửa trực tiếp trên lưới (`MeshEditor.swift`):
1. **Khoanh vùng chọn (Lasso) + Undo**: Vẽ vùng chọn 2D chiếu lên lưới 3D.
2. **Xóa mesh nhiễu**: Xóa tam giác trong vùng chọn hoặc xóa cụm nhiễu rời.
3. **Làm kín lỗ (Hole Filling)**: Khoanh hoặc chọn biên lỗ hở để đan vá mặt kín mượt.
4. **Hiệu chỉnh & khớp hình học CAD**: Khớp mặt phẳng (Plane), đường thẳng (Line), đường cong mượt (Curve), hình tròn / trụ (Circle / Cylinder), hình cầu (Sphere) để phục vụ đo đạc và reverse engineering.


## v5 – Lõi 1 mm + Luật hở 2 mm + Công cụ hậu kỳ (kiểu Creality / Elegoo)

### Lõi quét (giữ nguyên cách quét live sáp xanh)
- TSDF `288³` × `1.0 mm` (khối 28.8 cm), ICP chia khối không giới hạn điểm (hết mất bám ở ~400k).
- Đỉnh Surface Nets chiếu mặt phẳng có giảm chấn: mặt phẳng/cong giữ mịn, góc vuông sắc hơn, vẫn hàn kín (không chia ô).
- **Luật hở 2 mm**: lọc điểm trên vách sâu ≥ 2 mm, bỏ quad có cạnh ≥ 2 mm, bỏ giao cắt giả qua vách; mép hở chỉ làm mượt dọc theo mép, không bo tròn/co vào khe.
- Cổng keyframe RMS nới lên `2.7 mm` để quét xa 500–750 mm vẫn tích hợp.

### Hậu kỳ sau khi quét (màn hình Model View)
- **Xoay 3D / Khoanh chọn**: vẽ vòng lasso bằng 1 ngón; `Mặt trước` / `Xuyên thấu`, `+ Cộng` / `− Trừ`, `Bỏ chọn`; vùng chọn tô màu cam.
- **Hoàn tác** tối đa 8 bước.
- **Xóa nhiễu**: Xóa vùng chọn · Giữ vùng chọn (xóa ngoài) · Tự dọn mảnh nhiễu rời.
- **Làm kín**: Vá lỗ vùng chọn · Tự vá các lỗ nhỏ (vòng thu dần + làm mượt song-Laplacian như sáp).
- **Chỉnh hình học**: Mặt phẳng · Đường thẳng/Cạnh (mép biên, giao tuyến 2 mặt) · Mặt cong (làm mượt) · Hình tròn (Ø) · Hình trụ (Ø) · Hình cầu (R) — có hiển thị kích thước và sai số cũ.
- Xuất file: STL/OBJ và cả PLY/XYZ/ASC đều theo mesh đã chỉnh (file `goc_*.ply` vẫn là dữ liệu gốc).
