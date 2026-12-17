# Yêu Cầu & Lộ Trình Scan3D (TrueDepth iOS)

## Trạng thái hiện tại: Lưới gốc `1.0 mm` siêu mịn + Lưới live `2.0 mm` mịn nhẹ + Chống nóng/nháy màn

Bản cập nhật tách biệt hoàn toàn giữa **lưới gốc `1.0 mm`** để xuất file và **lưới live `2.0 mm`** để quan sát trực tiếp, giúp giảm mạnh tải CPU/GPU trên iPhone XS Max (chip A12) nhưng vẫn giữ bề mặt sáp xanh mịn để dễ bắt lỗi trong lúc quét:

| Thành phần | Thiết lập & tối ưu đang dùng |
|---|---|
| **Lưới gốc `1.0 mm` & Live `2.0 mm`** ([Mesher.swift](file:///T:/Scan%203d/App/Mesher.swift)) | Lưới TSDF `256³`, voxel `1.0 mm` (`25.6 cm`), `truncFront = 5 mm`, `truncBack = 3 mm`, `step = 0.9 mm`. Khi quét dùng `makeSnapshot(stride: 2)` trích ở mức `2.0 mm` (`minWeight = 8`, Taubin `1` pass — mịn dễ soi lỗi nhưng nhẹ ~8× voxel). Khi bấm **Dừng** mới trích **1 lần duy nhất** ở full `1.0 mm` (`minWeight = 10`, Taubin `2` pass) cho xem 3D & xuất STL/OBJ. |
| **Chống nóng & Chống nháy màn** ([App.swift](file:///T:/Scan%203d/App/App.swift), [Mesher.swift](file:///T:/Scan%203d/App/Mesher.swift)) | Đẩy `meshQueue` và `relocQueue` sang QoS `.utility` (chạy trên nhân tiết kiệm điện), tích hợp TSDF ở nhịp `15 fps` (ICP vẫn bám `30 fps`), thay `.physicallyBased` PBR bằng 2 `SCNMaterial` `.blinn` dùng chung, bọc cập nhật geometry trong `SCNTransaction` (`animationDuration = 0`), tắt MSAA và giới hạn `contentScaleFactor <= 2.0` trên `AROverlayView`, tự giãn nhịp vẽ live theo `thermalState` (`0.45s / 0.90s / 1.50s`). |
| **Auto-Marker 3D & Chế độ `Model tĩnh → No-Marker`** ([MarkerRelocalizer.swift](file:///T:/Scan%203d/App/MarkerRelocalizer.swift)) | Cập nhật auto-marker mỗi `10` khung hình tốt và tự dừng tạo thêm marker mới khi đạt `140` mốc khóa; Drost 4D PPF 12-bin góc + Keyframe đa góc xoay giúp tự bám lại khi xoay vật góc ngẫu nhiên; hỗ trợ quét gần `lo = 0.06 m` (`120–800 mm`). |
