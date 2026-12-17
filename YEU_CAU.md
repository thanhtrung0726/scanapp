# Yêu Cầu & Lộ Trình Phát Triển Scan3D (TrueDepth iOS)

Mục tiêu cốt lõi: Ứng dụng quét 3D cho iPhone XS Max (camera TrueDepth) dùng cho thiết kế ngược (reverse engineering) vật thể 5–30 cm, ưu tiên **độ chính xác dưới 1 mm**, bề mặt **mịn như sáp đất nặn** (không áp texture màu), **bám model cực chắc** và **mượt ổn định**.

---

## Kiến Trúc Hiện Tại (v7.1 — Sửa Lỗi Mất Lưới Giữa Chừng + Lõi Mịn `efd34a0` + Bám Xa `40 cm`)

### 1. Bề Mặt Sáp Mịn Thuần `efd34a0` & Sửa Lỗi Tràn Trọng Số `sdf`
- **Khối TSDF `204³ × 1.5 mm = 30.6 cm`** (~51 MB RAM, dịch tâm lùi `4.5 cm` vào trong vật thể) với `truncFront = 6.0 mm`, `truncBack = 3.0 mm`, `step = 1.2 mm`, trọng số `max(1.5, 10 * cos²θ)`.
- **Sửa triệt để lỗi mất sạch mesh xanh sau ~1–2 giây quét ở v7**: khi `weight` chạm trần `240`, bản cũ chia mẫu số cho `min(240, oldW + wAdd) = 240` thay vì `totalW = oldW + wAdd`, làm `|sdf|` tăng vọt vượt ngưỡng và bị lọc giao cắt xóa mất toàn bộ lưới. Nay chia đúng cho `totalW` và chỉ kẹp `weight` ở `240`, kết hợp zero-crossing thuần `efd34a0`.
- Khôi phục **Taubin đồng đều `0.40 / -0.42`** mịn như sáp EM3D (bỏ `ridgeTaubinStep` gây rỗ).

### 2. Đồng Bộ Ngưỡng `minWeight = 24` (Live = Final, Không Hụt Mặt Khi Dừng)
- Live preview (mỗi 6 frame) và mesh cuối cùng dùng **chung một ngưỡng `minWeight = 24`** (~3 lượt IR thẳng / ~6–8 lượt góc nghiêng mới nối lưới).
- Bản sao lưu tự động `goc_*.ply` chạy ngầm (`silent: true`) không ghi đè dòng trạng thái bằng số đỉnh.

### 3. Bám Model Chắc Như `efd34a0` + Không Giới Hạn Điểm + Giữ Bám Xa `40 cm`
- **Một lượt lọc duy nhất `stride 2` chuẩn `efd34a0`** (`abs(2 px) < 5 mm`, `cosθ > 0.34`): tách `scanSamples` (≤ thanh độ sâu `200–400 mm`, mặc định `400 mm`, biên ngang `±19 cm`) và `trackSamples` (`15–65 cm`, biên ngang `±22 cm`).
- Khi ở trong vùng quét `≤ 40 cm`, ICP chỉ chạy trên `scanSamples` sạch để không bị nền xa `40–65 cm` kéo nhiễu; chỉ chuyển sang `trackSamples` khi đưa máy ra quá `40 cm` để giữ bám liên tục kèm banner cam `Quá xa`.
- Kiểm tra `isFinite` trước khi cập nhật `pose` và siết giới hạn phục hồi (`recovering` sau `lostFrames ≥ 3`).

### 4. Giao Diện Tối Giản 3 Trạng Thái
- `idle`: Camera + thanh chỉnh độ sâu `200–400 mm` + nút **Quét** (hỗ trợ nút âm lượng +/-).
- `scanning`: Chỉ nút **Dừng** (nút âm lượng +/-) + lưới sáp xanh live + banner `Quá xa` / `Mất bám`.
- `finished`: Model view 3D tự động + **Xuất file** (`STL`, `OBJ`, `PLY`, `XYZ`, `ASC`) + nút **Xóa** có xác nhận **Xóa / Không**.
