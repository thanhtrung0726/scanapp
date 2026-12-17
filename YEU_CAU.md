# Yêu Cầu & Lộ Trình Scan3D (TrueDepth iOS)

## Trạng thái hiện tại: Thuật toán mượt nhất `efd34a0` + Khóa vỏ bề mặt vĩnh viễn (`weight == 255`) + Tối ưu >100k điểm

| Thành phần | Kiến trúc đang dùng |
|---|---|
| **TSDF `efd34a0` + Khóa vỏ bề mặt (`weight == 255`)** ([Mesher.swift](file:///T:/Scan%203d/App/Mesher.swift)) | Lưới `192³ × 1.5 mm` (`truncFront = 6 mm`, `truncBack = 3 mm`, `step = 1.2 mm`, trọng số góc nhìn `wAdd = max(1.5, 8.0 * cos²θ)`). Khi voxel vùng bề mặt (`abs(newSdf) < 0.70`) tích lũy đủ `totalW >= 250` (~33 frame trực diện / ~1.2–1.5s), hệ thống khóa cứng `weight[idx] = 255` để giữ nguyên mesh đã quét không bị biến đổi hay đè lại; dùng mảng float đóng gói (`Data`) cho `SCNGeometrySource`. |
| **Lấy mẫu & ICP Point-to-Plane `efd34a0` ổn định** ([App.swift](file:///T:/Scan%203d/App/App.swift)) | `stride 2`, ngưỡng gần `14 cm`, nhảy độ sâu `< 5 mm`, góc `cosθ > 0.34`; ICP `8` vòng, `minPairs = 100`, `rms < 3 mm`. Khi mất bám giữ nguyên pose tốt cuối cùng để xoay nhẹ về góc cũ là bám lại ngay. |
| **Chống lag / cạn điểm khi vượt 100k** ([App.swift](file:///T:/Scan%203d/App/App.swift)) | `icpCloud` `28,000` điểm ở bước `3.5 mm` (có back-face culling), `model` cập nhật mỗi `3` frame tốt (`stride 2`, trần `220,000`), live mesh giãn nhịp thông minh (`0.20s` → `0.35s` → `0.55s` theo số mặt & nhiệt độ máy). |
| **Tự động xuất `Scan3D.ipa` vào `Downloads`** ([build.yml](file:///T:/Scan%203d/.github/workflows/build.yml)) | Workflow giữ artifact `Scan3D-ipa` và cập nhật release `latest` chứa `Scan3D.ipa` để tải thẳng về `C:\Users\thanh\Downloads\Scan3D.ipa`. |
