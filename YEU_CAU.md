# Yêu Cầu & Lộ Trình Scan3D (TrueDepth iOS)

## Trạng thái hiện tại: Thuật toán mượt `efd34a0` + Khóa vỏ bề mặt (`weight == 255`) + Auto-Marker 2-frame chống nhảy sai

| Thành phần | Kiến trúc đang dùng |
|---|---|
| **TSDF `efd34a0` + Khóa vỏ bề mặt (`weight == 255`)** ([Mesher.swift](file:///T:/Scan%203d/App/Mesher.swift)) | Lưới `192³ × 1.5 mm` (`truncFront = 6 mm`, `truncBack = 3 mm`, `step = 1.2 mm`, `wAdd = max(1.5, 8.0 * cos²θ)`). Khi voxel vùng bề mặt (`abs(newSdf) < 0.70`) đạt `totalW >= 250` (~33 frame trực diện), khóa cứng `weight[idx] = 255` để giữ nguyên mesh đã quét không bị biến đổi hay đè lại; dùng mảng float đóng gói (`Data`) cho `SCNGeometrySource`. |
| **Lấy mẫu & ICP Point-to-Plane `efd34a0`** ([App.swift](file:///T:/Scan%203d/App/App.swift)) | `stride 2`, ngưỡng gần `14 cm`, nhảy độ sâu `< 5 mm`, góc `cosθ > 0.34`; `icpCloud` `28,000` điểm ở bước `3.5 mm` có back-face culling; ICP `8` vòng, `minPairs = 100`, `rms < 3 mm`; live mesh giãn nhịp (`0.20s` → `0.35s` → `0.55s`) và `model` ghi mỗi `3` frame tốt chống lag >100k điểm. |
| **Auto-Marker 3D & Relocalize xác thực 2 frame** ([MarkerRelocalizer.swift](file:///T:/Scan%203d/App/MarkerRelocalizer.swift), [App.swift](file:///T:/Scan%203d/App/App.swift)) | Tạo tối đa `180` điểm mốc vàng tự động (PPF 12-bin + Keyframe, siết đồng thuận pháp tuyến `dot > 0.68`, tỷ lệ `0.35 / 0.38`) trên `relocQueue` mỗi `15` frame tốt. Khi mất bám `>= 5` frame mới tìm góc lại, và buộc ứng viên đạt chuẩn khắt khe **2 frame liên tiếp** (`rms < 0.0017 / 0.0018`, `inlier >= 0.60 / 0.58`, `>= 250 / 220` cặp) trước khi chốt pose mới — chống nhảy sai hoàn toàn. |
| **Tự động xuất `Scan3D.ipa` vào `Downloads`** ([build.yml](file:///T:/Scan%203d/.github/workflows/build.yml)) | Workflow giữ artifact `Scan3D-ipa` và cập nhật release `latest` chứa `Scan3D.ipa` để tải thẳng về `C:\Users\thanh\Downloads\Scan3D.ipa`. |
