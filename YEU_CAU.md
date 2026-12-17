# Yêu Cầu & Lộ Trình Phát Triển Scan3D (TrueDepth iOS)

Mục tiêu cốt lõi: Ứng dụng quét 3D cho iPhone XS Max (camera TrueDepth) dùng cho thiết kế ngược (reverse engineering) vật thể 5–30 cm, ưu tiên **độ chính xác dưới 1 mm**, bề mặt **mịn như sáp đất nặn** (không áp texture màu), **giữ góc cạnh nhỏ ít bo tròn**, **bám model cực chắc** và **mượt ổn định**.

---

## Kiến Trúc Hiện Tại (v6.2 — Sáp Mịn Liền Khối `1.25 mm` + Bảo Vệ Góc Nhỏ)

### 1. Bề Mặt Sáp Mịn Liền Khối `efd34a0` Kết Hợp Giữ Góc Nhỏ
- **Khối TSDF `240³ × 1.25 mm = 30.0 cm`** (dịch tâm lùi `5 cm` vào trong vật thể) với `truncFront = 5.0 mm`, `truncBack = 2.4 mm` (`> 1.732 × 1.25 mm` đường chéo cell để 8 góc ô luôn đủ dữ liệu, **tuyệt đối không thủng mảng / chia ô**).
- **Live preview 1:1 nguyên độ phân giải** (6 frame/lần = ~5 Hz, không downsample `2 mm`, không cắt cạnh tam giác gây rách lưới).
- **Trọng số tia `cos³θ` + khóa chống mài góc**: chỉ tia chiếu gần vuông góc mới định hình chính bề mặt; khi voxel đã hội tụ (`obs ≥ 12`, `weight ≥ 28`), chặn tia xiên (`cosθ < 0.65`) và khóa trần ở `36` lượt (vẫn cho phép tia trực diện khắc mở góc khuất).
- **Làm mịn Taubin bảo vệ góc (`d⁴`)**: `ridgeTaubinStep` trọng số `max(0.05, cos⁴(n_a, n_b))` với `+0.38 / -0.395` giúp mặt phẳng/cong vẫn mịn như sáp mà cạnh 90° không bị kéo bo tròn.
- **Lọc depth map giữ cạnh**: trung bình vi mô chặt `1.1 mm` + pháp tuyến thích nghi (`x±2/y±2` trên mặt phẳng và tự siết về `x±1/y±1` ngay sát cạnh sắc).

### 2. Tích Hợp 30 fps + Gating Đa Lượt IR
- Tích hợp TSDF liên tục mỗi frame bám tốt (`rms < 0.0021`, mượt như `efd34a0`), đồng thời yêu cầu đúng nhiều khung hình độc lập trước khi nối lưới (`minObs = 4, minAvgWeight = 8` khi live; `minObs = 5, minAvgWeight = 12` khi hoàn tất; tự lùi `minObs = 2` nếu dừng quá nhanh `< 1 giây`).

### 3. Giới Hạn Độ Sâu `40 cm` & Cảnh Báo Quá Xa Không Mất Bám
- Thanh chỉnh độ sâu khóa **`200–400 mm` (mặc định `360 mm`)**, biên ngang rộng `±19 cm` để ôm trọn model lớn.
- **Vùng đệm bám từ xa (`40–68 cm`)**: khi đưa máy ra quá `40 cm`, app hiện banner cam `"Quá xa (> ... mm) — đưa máy lại gần (đang giữ bám)"`, ngừng tích hợp sai số nhưng vẫn giữ bám ICP liên tục ở nền.

### 4. Bám Model Bền Bỉ Không Giới Hạn Điểm
- Hệ mốc ICP phân khối `3 mm` (`icpBlocks`, trung bình tối đa 10 lượt mỗi mốc) với tốc độ hằng định mọi kích thước quét, loại bỏ hoàn toàn tình trạng mất bám / đứng quét ở ~400k điểm.
- Huber ICP (~850 mẫu/vòng), tra dự phòng 4 ô lân cận khi xoay góc mới và tự bắt lại (`relocalization`).

### 5. Giao Diện Tối Giản 3 Trạng Thái
- `idle`: Camera + thanh chỉnh độ sâu `200–400 mm` + nút **Quét** (hỗ trợ nút âm lượng +/-).
- `scanning`: Chỉ nút **Dừng** (nút âm lượng +/-) + lưới sáp xanh live + banner `Quá xa` / `Mất bám`.
- `finished`: Model view 3D tự động + **Xuất file** (`STL`, `OBJ`, `PLY`, `XYZ`, `ASC`) + nút **Xóa** có xác nhận **Xóa / Không**.
