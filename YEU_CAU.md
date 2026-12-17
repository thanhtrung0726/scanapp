# Yêu Cầu & Lộ Trình Phát Triển Scan3D (TrueDepth iOS)

Mục tiêu cốt lõi: Ứng dụng quét 3D cho iPhone XS Max (camera TrueDepth) dùng cho thiết kế ngược (reverse engineering) vật thể 5–30 cm, ưu tiên **độ chính xác dưới 1 mm**, bề mặt **mịn như sáp đất nặn** (không áp texture màu), **bám model cực chắc** và tự phục hồi tức thì khi mất bám.

---

## Kiến Trúc Hiện Tại (v8.1 — Quét Thô Chuẩn `efd34a0` + Quét Mịn Sửa Đè `≥ 0.5 mm` + Bắt Lại Tức Thì Từ Vị Trí 0)

### 1. Lần 1 (Quét Thô) Dùng Nguyên Lõi Bản Mượt Nhất `efd34a0`
- **TSDF `192³ × 1.5 mm = 28.8 cm`**, `truncFront = 6.0 mm`, `truncBack = 3.0 mm`, `step = 1.2 mm`, `minWeight = 12`, thanh độ sâu `200–800 mm` (mặc định `450 mm`), biên `±16 cm`.
- **Mốc ICP phẳng `icpCloud`** tối đa `90,000` điểm bất biến (`3 mm`), chiếu toàn cục trực tiếp không cắt block, tích hợp & bám liên tục 30 fps như `efd34a0`.

### 2. Lần 2 (Quét Mịn & Tự Sửa Đè `≥ 0.5 mm`)
- **`prepareFineFromCoarse()`**: phóng mượt nền thô lên lưới mịn `232³` (`0.95–1.25 mm`, `weight = 18`), đồng thời giữ bộ tích lũy Lần 2 tách riêng (`fineSdf` / `fineWeight`) để không bị nền thô làm bo mép.
- **Tự động sửa đè thông minh (`makeSnapshot()`)**: ở những vùng Lần 2 quét đủ chắc (`fineWeight ≥ 20`):
  - Nếu sai lệch thực tế **`≥ 0.5 mm`** (`abs(fs - cs) * truncFront >= 0.0005`): **sửa đè 100%** bằng giá trị Lần 2 (gọt sạch góc bo thừa của Lần 1 hoặc đắp đủ chi tiết lõm).
  - Trong dải `0.25–0.50 mm`: chuyển tiếp mượt để không tạo gờ nối giữa vùng cũ và mới; dưới `0.25 mm` cộng trung bình tăng mịn.
- Giới hạn Lần 2 chỉ nạp tia chính xác gần **`≤ min(depth, 400 mm)`** (`xyMax = ±19 cm`), vẫn dùng `trackSamples` (`≤ 65 cm`) giữ bám kèm banner cam `Quá xa`.

### 3. Mất Bám Reset Về 0 & Tự Bắt Bám Lại Tức Thì
- Khi `lostFrames ≥ 3` (hoặc lúc mới vào Lần 2 / `Quét Bồi Mịn`), `pose` được reset về **`0` (`matrix_identity_float4x4`)** nhưng vẫn giữ lại `lastGoodPose`, `homeFrontCentroid` (tâm bề mặt trước Frame #1) và `anchorQuat`.
- **`tryRelocalize`**: sửa lỗi bị đẩy sâu 6 cm vào tâm vật ở v8 — căn thẳng theo **tọa độ bề mặt trước thật** qua 4 nhóm ứng viên (vị trí `0 -> homeFrontCentroid`, con quay `lastGoodPose`, vị trí cũ gần nhất, và 8 hướng xoay 360° có bù độ dày bề mặt), **khớp thành công là bám lại ngay trong 1 frame** không cần chờ 2 frame liên tiếp.
