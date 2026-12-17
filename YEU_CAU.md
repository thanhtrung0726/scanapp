# Yêu Cầu & Lộ Trình Phát Triển Scan3D (TrueDepth iOS)

Mục tiêu cốt lõi: Ứng dụng quét 3D cho iPhone XS Max (camera TrueDepth) dùng cho thiết kế ngược (reverse engineering) vật thể 5–30 cm, ưu tiên **độ chính xác dưới 1 mm**, bề mặt **mịn như sáp đất nặn** (không áp texture màu), **bám model cực chắc** và tự phục hồi tức thì khi mất bám.

---

## Kiến Trúc Hiện Tại (v8.2 — Khóa Cứng Voxel Đã Hội Tụ `weight = 160` + Quét 2 Lần Sửa Đè `≥ 0.5 mm`)

### 1. Khóa Cứng Bề Mặt Đã Quét Đủ Mịn (`lockWeight = 160`)
- Khắc phục triệt để hiện tượng phần sáp xanh tự biến dạng theo chuyển động muộn (ví dụ nhắm mắt khi quét mặt hay tia xiên góc làm nhòe cạnh cũ):
  - Trước v8.2, khi `weight` chạm trần `240`, mỗi khung hình vẫn ghi đè ~4% vào trung bình trượt khiến bề mặt liên tục bị thay đổi.
  - Từ v8.2: khi một voxel đạt **`weight ≥ 160`** (~15–18 khung hình trực diện ≈ `0.5–0.6 giây`, còn tia xiên yếu `cos²θ` nhỏ cần ~70–100 khung hình nên không bao giờ khóa nhầm từ góc nghiêng), voxel đó được **khóa cứng hoàn toàn** trong cả Lần 1 và Lần 2.

### 2. Lần 1 (Quét Thô Chuẩn `efd34a0`) & Lần 2 (Quét Mịn Sửa Đè `≥ 0.5 mm`)
- **Lần 1**: TSDF `192³ × 1.5 mm = 28.8 cm`, `truncFront = 6.0 mm`, `truncBack = 3.0 mm`, `step = 1.2 mm`, `minWeight = 12`, thanh độ sâu `200–800 mm` (mặc định `450 mm`), biên `±16 cm`, mốc ICP `icpCloud` bất biến tối đa `90,000` điểm.
- **Lần 2**: `prepareFineFromCoarse()` giữ nguyên bản thô làm nền (`weight = 18`) và tách riêng bộ tích lũy mịn `fineSdf` / `fineWeight` (`232³`, `0.95–1.25 mm`, chỉ nạp tia chính xác gần `≤ min(depth, 400 mm)`). Khi `fineWeight ≥ 20`, mọi vùng lệch **`≥ 0.5 mm`** được sửa đè 100% và tự khóa cứng khi đạt `fineWeight = 160`.
- **Quét Bồi Mịn**: gọi `commitFineLayerForResume()` dồn lớp mịn vừa quét vào nền và mở khóa lớp mới để người dùng có thể sửa bồi thêm.

### 3. Mất Bám Reset Về 0 & Tự Bắt Bám Lại Tức Thì
- Khi `lostFrames ≥ 3` (hoặc lúc mới vào Lần 2 / `Quét Bồi Mịn`), `pose` reset về `0` (`matrix_identity_float4x4`), còn `tryRelocalize` bắt khớp ngay trong 1 frame theo tọa độ bề mặt trước thật (`homeFrontCentroid`, `lastGoodPose`, `CoreMotion` 360° có bù độ dày bề mặt).
