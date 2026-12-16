# Yêu Cầu & Lộ Trình Phát Triển Scan3D (TrueDepth iOS)

Mục tiêu cốt lõi: Ứng dụng quét 3D cho iPhone XS Max (camera TrueDepth) dùng cho thiết kế ngược (reverse engineering) vật thể 5–30 cm, ưu tiên **độ chính xác dưới 1 mm**, bề mặt **mịn như sáp đất nặn** (không áp texture màu), **bám model cực chắc** và **mượt ổn định không tụt hiệu năng** khi quét lâu.

---

## Kiến Trúc Hiện Tại (v6 — Multi-Hit TSDF `1.0 mm` + Giới Hạn `40 cm` Giữ Bám)

### 1. Giới Hạn Độ Sâu `40 cm` & Cảnh Báo Quá Xa Không Mất Bám
- Thanh chỉnh độ sâu khóa tối đa **`400 mm` (`200–400 mm`, mặc định `360 mm`)** để chỉ tích hợp dữ liệu trong vùng TrueDepth chuẩn xác nhất.
- Nới rộng biên ngang (`±19 cm`, tổng vùng nhìn ngang `38 cm`) và khối TSDF **`304³ × 1.0 mm = 30.4 cm`** (dịch tâm lùi `5.5 cm` vào trong vật thể) để ôm trọn model lớn.
- **Vùng đệm bám từ xa (`40–68 cm`)**: Khi lỡ đưa máy ra quá `40 cm`, app hiện banner cam `"Quá xa (> ... mm) — đưa máy lại gần (đang giữ bám)"`, **ngừng tích hợp điểm sai số** nhưng vẫn chạy ICP bám liên tục ở nền nên **không bao giờ mất bám**; đưa máy lại `< 40 cm` là quét nối tiếp ngay lập tức.

### 2. Tích Lũy Đa Lượt Tia IR Trước Khi Dựng Mesh (Chống Rỗ & Chống Bo Góc Khuất)
- Mỗi voxel lưu riêng bộ đếm số khung hình thực tế đã quan sát (`obsCount` kèm `lastStamp` chống 1 frame cộng dồn nhiều pixel).
- **Không dựng mesh ngay từ lần bắn đầu tiên**:
  - Live preview (`2 mm` downsample): chỉ hiện lưới sáp xanh ở vùng đã có `≥ 3` lượt IR độc lập; đồng thời phủ điểm xanh nhạt trực tiếp để thấy rõ vùng mới đang gom tia.
  - Mesh cuối (`1.0 mm`): đòi hỏi **`obsCount ≥ 4` và `weight ≥ 10`**:
    - Mặt phẳng trực diện hội tụ sau **4 lượt IR** rồi mới nối lưới -> mịn như sáp, triệt nhiễu 1 frame.
    - Góc khuất / mặt nghiêng có `cos²θ` nhỏ hơn tự động đòi **5–7 lượt IR** mới nối lưới -> nét hơn, tránh bo tròn sớm.
- **Khóa trần chống sai số tích lũy**: Khi voxel đạt `≥ 16` lượt quan sát hội tụ sẽ chặn tia xiên yếu (`cosθ < 0.62`) và dừng cập nhật ở ngưỡng `28` lượt (vẫn cho phép tia trực diện khắc khoảng trống mở góc khuất).

### 3. Quy Tắc Khe Hở `> 2.0 mm` Nghiêm Ngặt & Giữ Góc Sắc Không Chia Ô
- Lọc nhảy độ sâu 1 pixel (`< 2.0 mm`) ngay từ depth map để diệt 100% điểm bay vắt ngang khe hở.
- Khắc bất đối xứng (`truncFront = 4.5 mm`, `truncBack = 1.4 mm < 2.0 mm`) + chặn giao cắt giả (`|sa - sb| ≤ 0.72`).
- Cấm nối mọi tam giác có cạnh **`> 2.0 mm`** tại lưới `1.0 mm`.
- Chiếu mặt phẳng giảm chấn (`lambda = 0.50`) + hàn đỉnh liền (không tách tile/mảng) + làm mịn Taubin giữ cạnh (`smoothRidgePreserving`) khóa đỉnh biên hở để mép khe `> 2 mm` không bị co tròn.

### 4. Bám Model Bền Bỉ Không Giới Hạn Điểm (Hết Mất Bám & Đứng Quét Ở 400k Điểm)
- Loại bỏ hoàn toàn bảng băm `model` `1 mm` gây lag/rehash khi đạt ~400k điểm.
- Dùng hệ mốc ICP phân khối `3 mm` (`icpBlocks`, trung bình hóa tới 10 lượt mỗi mốc) với tốc độ hằng định mọi kích thước vật thể.
- Tối ưu ICP: chọn mẫu đều ~850 điểm/vòng, tra dự phòng 4 ô lân cận khi xoay góc mới, trọng số bền vững **Huber** (`delta = 2 mm`), và cơ chế **tự bắt lại (relocalization)** mở rộng biên độ khi vừa khôi phục bám.

### 5. Giao Diện Tối Giản 3 Trạng Thái
- `idle`: Camera + thanh chỉnh độ sâu `200–400 mm` + nút **Quét** (hỗ trợ nút âm lượng +/-).
- `scanning`: Chỉ nút **Dừng** (nút âm lượng +/-) + lưới sáp xanh live + banner cảnh báo `Quá xa` / `Mất bám`.
- `finished`: Model view 3D tự động + **Xuất file** (`STL`, `OBJ`, `PLY`, `XYZ`, `ASC`) + nút **Xóa** có hộp thoại xác nhận **Xóa / Không**.
