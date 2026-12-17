# Yêu Cầu & Lộ Trình Phát Triển Scan3D (TrueDepth iOS)

Mục tiêu cốt lõi: Ứng dụng quét 3D cho iPhone XS Max (camera TrueDepth) dùng cho thiết kế ngược (reverse engineering) vật thể 5–30 cm, ưu tiên **độ chính xác dưới 1 mm**, bề mặt **mịn như sáp đất nặn** (không áp texture màu), **bám model cực chắc** và **mượt ổn định**.

---

## Kiến Trúc Hiện Tại (v7 — Lõi Mịn `efd34a0` Thuần + ICP Phân Khối Không Giới Hạn + Giữ Bám Xa `40 cm`)

### 1. Bề Mặt Sáp Mịn Thuần `efd34a0` (Hết Rỗ Hoàn Toàn)
- **Khối TSDF `204³ × 1.5 mm = 30.6 cm`** (~51 MB RAM, dịch tâm lùi `4.5 cm` vào trong vật thể) với `truncFront = 6.0 mm`, `truncBack = 3.0 mm`, `step = 1.2 mm`, trọng số `max(1.5, 10 * cos²θ)`.
- **Loại bỏ hoàn toàn nguyên nhân gây rỗ của v6.2**: bỏ `ridgeTaubinStep` (từng nhầm nhiễu speckle thành cạnh sắc rồi giữ nguyên thành vết rỗ), bỏ khóa `oldObs >= 12` và phạt `lastStamp` gây lệch trọng số giữa các voxel kề nhau, khôi phục **Taubin đồng đều `0.40 / -0.42`** mịn như sáp EM3D.
- **Chặn màng giả qua khe hở**: chặn giao cắt nhảy `abs(sa - sb) > 1.35` ở cả bước nội suy cạnh và nối quad.

### 2. Đồng Bộ Ngưỡng `minWeight = 30` (Live = Final, Không Hụt Mặt Khi Dừng)
- Live preview (mỗi 6 frame) và mesh cuối cùng dùng **chung một ngưỡng `minWeight = 30`**:
  - Mặt phẳng trực diện tích lũy ~3–4 lượt IR (~0.1–0.15 giây), góc nghiêng/khuất ~6–9 lượt IR mới nối lưới.
  - Khi bấm **Dừng**, không còn hiện tượng siết ngưỡng làm mất hàng loạt tam giác như bản cũ (`200k mặt` khi quét vẫn giữ nguyên `200k mặt (~100k đỉnh)` lúc hoàn tất).
  - Bản sao lưu tự động `goc_*.ply` chạy ngầm (`silent: true`) không ghi đè dòng trạng thái bằng số đỉnh khiến nhầm lẫn giữa mặt (`F`) và đỉnh (`V`).

### 3. Bám Model Chắc Như `efd34a0` + Không Giới Hạn Điểm + Giữ Bám Xa `40 cm`
- **Một lượt lọc duy nhất `stride 2` chuẩn `efd34a0`** (`abs(2 px) < 5 mm`, `cosθ > 0.34`): bỏ bộ lọc `1 px` làm mất tới 40–60% điểm ở sườn nghiêng và gây nhiễu pháp tuyến.
- **`scanSamples` (≤ thanh độ sâu, khóa `200–400 mm`, mặc định `400 mm`, biên ngang `±19 cm`)**: dùng để tích hợp TSDF và bổ sung mốc ICP mỗi frame đạt `rms < 0.0025` / `0.0022`.
- **`trackSamples` (`15–65 cm`, biên ngang `±22 cm`)**: luôn dùng toàn bộ mật độ để chạy ICP bám mượt ngay cả khi đưa máy lùi ra xa `40–65 cm` (báo banner cam `Quá xa`, không tích hợp sai số vào mesh nhưng không mất bám).
- **ICP phân khối `3 mm` không giới hạn điểm**: bỏ trần 15k/45k mốc, khôi phục nguyên công thức Gauss-Newton & tra lưới 1 ô `ref[v * gw + u]` của `efd34a0` (không cắt mặt nghiêng `camFwd`, không kéo mép 4 ô lân cận, không hạ mẫu quá thưa).

### 4. Giao Diện Tối Giản 3 Trạng Thái
- `idle`: Camera + thanh chỉnh độ sâu `200–400 mm` + nút **Quét** (hỗ trợ nút âm lượng +/-).
- `scanning`: Chỉ nút **Dừng** (nút âm lượng +/-) + lưới sáp xanh live + banner `Quá xa` / `Mất bám`.
- `finished`: Model view 3D tự động + **Xuất file** (`STL`, `OBJ`, `PLY`, `XYZ`, `ASC`) + nút **Xóa** có xác nhận **Xóa / Không**.
