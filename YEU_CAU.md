# Yêu Cầu & Lộ Trình Scan3D (TrueDepth iOS)

## Trạng thái hiện tại: Chất lượng sáp mịn chuẩn `efd34a0` trên nền Live Dirty-Chunk `32³`

Bản cập nhật khôi phục hoàn toàn độ mịn sáp lì của bản mượt nhất `efd34a0` (cả khi xem live lẫn file gốc STL/OBJ) trong khi giữ nguyên tốc độ cập nhật theo khối `32³` (`10 Hz`):

| Thành phần | Thiết lập chuẩn đang dùng |
|---|---|
| **Chuẩn TSDF & Sáp lì `efd34a0`** ([Mesher.swift](file:///T:/Scan%203d/App/Mesher.swift)) | Lưới `192³ × 1.5 mm`, `truncFront = 6 mm`, `truncBack = 3 mm`, `step = 1.2 mm`, tích hợp đầy đủ từng tia (tự khóa voxel tại `weight == 240`), Surface Nets `minWeight = 12` + Taubin `0.40 / -0.42` (`1` pass live / `2` pass final) và material `.physicallyBased` (`roughness = 0.40`) dùng chung. |
| **Live Dirty-Chunk `32³` khít biên** ([Mesher.swift](file:///T:/Scan%203d/App/Mesher.swift), [App.swift](file:///T:/Scan%203d/App/App.swift)) | Chia `216` khối `32³`, mỗi `0.10 s` chỉ trích tối đa `6` khối bẩn (`minWeight = 12`, `smoothPasses = 1`), ghim đỉnh biên khối khi Taubin để bề mặt mịn như sáp mà ghép khít tuyệt đối giữa các khối, và luôn tính lại pháp tuyến tam giác hướng ra ngoài. |
| **Lọc nhiễu & ICP chuẩn `efd34a0`** ([App.swift](file:///T:/Scan%203d/App/App.swift), [MarkerRelocalizer.swift](file:///T:/Scan%203d/App/MarkerRelocalizer.swift)) | Giữ quét sát từ `8 cm` (`lo = 0.08 m`, `120–800 mm`), siết sạch nhiễu rìa (`abs(p.x/y) < 0.145`, `abs(delta z) < 0.005`), ICP `stride 4` đầy đủ (`minPairs = 80 / 100`), và siết chuẩn tự bám lại qua auto-marker vàng lên `rms < 0.0020 && inlierRatio >= 0.45` để không bao giờ ghi lệch lớp vào TSDF. |
