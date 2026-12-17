# Yêu Cầu & Lộ Trình Phát Triển Scan3D (TrueDepth iOS)

Mục tiêu cốt lõi: Ứng dụng quét 3D cho iPhone XS Max (camera TrueDepth) dùng cho thiết kế ngược (reverse engineering) vật thể 5–30 cm, ưu tiên **độ chính xác dưới 1 mm**, bề mặt **mịn như sáp đất nặn** (không áp texture màu), **bám model cực chắc** và tự động phục hồi mượt khi mất bám.

---

## Kiến Trúc Hiện Tại (v8 — Quét 2 Lần Thô -> Mịn Tự Ghép + Cân Bằng Tự Bắt Lại)

### 1. Quy Trình Quét 2 Lần Tự Động Ghép (Coarse-to-Fine Auto-Merge)
- **Lần 1 — Quét Thô (`Quét Lần 1 (Quét Thô)` -> `Xong Lần 1`)**:
  - Khối TSDF `192³ × 1.6 mm = 30.7 cm` (`truncFront = 6.4 mm`, `truncBack = 3.2 mm`, `minWeight = 14`), tầm nhìn rộng (`200–500 mm`, mặc định `420 mm`, biên `±21 cm`) để quét bao trọn hình dáng 3D của vật một cách dễ dàng và dựng bộ khung ICP toàn cục bất biến.
- **Tự động chuyển tiếp & ghép (`Quét Lần 2 (Quét Mịn & Tự Ghép)` -> `Hoàn Tất & Ghép`)**:
  - `TSDFMesher.prepareFineFromCoarse()` tính hộp bao 3D khít của Lần 1 (`+5 cm` lề), giữ một bộ đệm duy nhất `232³` (`~62 MB RAM`) ở độ phân giải mịn **`0.95–1.25 mm`**, nội suy tam tuyến trường SDF từ Lần 1 sang Lần 2 với trọng số hạt giống mềm `w_seed = 18`.
  - Lần 2 khóa bám thẳng vào bộ khung `icpCloud` bất biến của Lần 1 (không bị trôi sai số tích lũy), chỉ nạp tia chính xác gần **`≤ min(depth, 400 mm)`** để bồi đắp chi tiết mịn (trọng số lên tới `240`, áp đảo `w_seed = 18` theo tỷ lệ ~13:1) trong khi các vùng chưa quét lại vẫn giữ liền mạch từ Lần 1, **không tạo hai lớp chồng chéo hay đường ghép**.
- **Bồi mịn nhiều lượt (`Quét Bồi Mịn`)**: từ màn hình kết thúc có thể quay lại quét bồi thêm chi tiết lên chính khối lưới mịn hiện tại.

### 2. Mốc ICP Bất Biến & Về Vị Trí Cân Bằng Khi Mất Bám
- **Bỏ hoàn toàn cập nhật đè mốc ICP cũ**: `icpCloud` phân khối `2.4 cm` lưu điểm `3 mm` bất biến một chiều (không giới hạn số điểm, không còn vòng lặp trôi dần khi quét lâu).
- **Set về vị trí cân bằng khi mất bám (`lostFrames ≥ 3`)**: ngay khi mất bám (hoặc khi bắt đầu Lần 2 / Bồi mịn), mô hình xanh tự động được đưa về **vị trí cân bằng chính giữa khung hình** (`equilibriumPose`, nhìn thẳng trục máy ở độ sâu hiện tại) kèm thông báo xanh ngọc để người dùng căn khớp dễ dàng.
- **Tự bắt lại 360° hỗ trợ con quay (`tryRelocalize`)**: thử khớp từ vị trí cân bằng, góc tuyệt đối CoreMotion (`anchorQuat -> qNow`) và 7 góc xoay 360°; yêu cầu 2 khung hình khớp liên tiếp ổn định mới mở lại tích hợp TSDF.

### 3. Giới Hạn Độ Sâu & Xuất File Đầy Đủ
- Vùng đệm bám từ xa (`≤ 65 cm`) giúp đưa máy ra `> 40 cm` ở Lần 2 vẫn giữ bám và hiện banner cam `Quá xa`.
- Hỗ trợ nút âm lượng +/- để bắt đầu/dừng từng lượt, xác nhận Xóa (Xóa / Không), xuất `STL`, `OBJ`, `PLY` (nhị phân/chữ), `XYZ`, `ASC`.
