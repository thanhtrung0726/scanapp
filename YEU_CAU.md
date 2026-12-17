# Yêu Cầu & Lộ Trình Scan3D (TrueDepth iOS)

## Trạng thái hiện tại: Thuật toán mượt nhất `efd34a0` (không khóa 3s, giữ nguyên bám khi mất góc, tối ưu chống lag >100k điểm)

| Thành phần | Kiến trúc đang dùng |
|---|---|
| **Thuật toán TSDF mượt chuẩn `efd34a0`** ([Mesher.swift](file:///T:/Scan%203d/App/Mesher.swift)) | Lưới `192³ × 1.5 mm` (`truncFront = 6 mm`, `truncBack = 3 mm`, `step = 1.2 mm`, trọng số góc nhìn `cos²θ` tối đa `240`), **không khóa voxel theo thời gian** để tia mới tiếp tục làm mịn tự nhiên; dùng mảng float đóng gói (`Data`) thay cho `SCNVector3` để giảm lag dựng lưới >100k điểm. |
| **Lấy mẫu & ICP Point-to-Plane `efd34a0` ổn định** ([App.swift](file:///T:/Scan%203d/App/App.swift)) | `stride 2`, ngưỡng gần `14 cm`, nhảy độ sâu `< 5 mm`, góc `cosθ > 0.34`; ICP `8` vòng, `minPairs = 100`, `rms < 3 mm`. Khi mất bám **giữ nguyên pose tốt cuối cùng** (bỏ `MarkerRelocalizer` tránh nhảy sai tọa độ), xoay nhẹ về góc cũ là bám lại ngay. |
| **Chống lag / cạn điểm khi vượt 100k** ([App.swift](file:///T:/Scan%203d/App/App.swift)) | `icpCloud` mở rộng lên `28,000` điểm ở bước `3.5 mm` (phủ trọn vòng 360°), `model` cập nhật mỗi `3` frame tốt (`stride 2`, trần `220,000`), live mesh giãn nhịp thông minh (`0.20s` → `0.35s` → `0.55s` theo số mặt & nhiệt độ máy). |
| **Tự động xuất `Scan3D.ipa` vào `Downloads`** ([build.yml](file:///T:/Scan%203d/.github/workflows/build.yml)) | Workflow giữ artifact `Scan3D-ipa` và cập nhật release `latest` chứa `Scan3D.ipa` để tải thẳng về `C:\Users\thanh\Downloads\Scan3D.ipa`. |
