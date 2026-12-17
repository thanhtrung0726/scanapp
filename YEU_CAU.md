# Yêu Cầu & Lộ Trình Scan3D (TrueDepth iOS)

## Trạng thái hiện tại: Mở khóa TSDF gọt mesh thừa + Halo `4` voxel khít mượt + Lọc mảnh rác

Bản cập nhật giải quyết triệt để hiện tượng khóa cứng sớm, mesh thừa trôi nổi và vệt ô vuông giữa các khối live `32³`:

| Thành phần | Thiết lập chuẩn đang dùng |
|---|---|
| **Mở khóa TSDF gọt sạch thừa** ([Mesher.swift](file:///T:/Scan%203d/App/Mesher.swift)) | Bỏ khóa cứng `if oldW < 240.0`; tích hợp liên tục theo trung bình trọng số (`newW = min(180.0, totalW)`) để tia không gian trống luôn gọt sạch mảng thừa & kéo bề mặt ôm sát model. Chỉ đánh dấu bẩn khi `(oldW < 12 && newW >= 12) || abs(newSdf - oldSdf) > 0.02`. |
| **Halo `4` voxel Taubin không đường nối** ([Mesher.swift](file:///T:/Scan%203d/App/Mesher.swift), [App.swift](file:///T:/Scan%203d/App/App.swift)) | Mỗi khối `32³` lấy thêm vùng đệm `4` voxel xung quanh (`popDirtyChunkSnapshots(maxCount: 10)`), bỏ ghim đỉnh biên `pinned`, chạy Taubin `0.40 / -0.42` + `recomputeNormals` trên cả vùng halo (`allIndices`) rồi chỉ giữ tam giác sở hữu (`ownedIndices`) — đỉnh và pháp tuyến giáp biên khớp tuyệt đối 100%, không còn vệt ô vuông. |
| **Chặn nhiễu siêu cận & Lọc mảnh rác cuối** ([App.swift](file:///T:/Scan%203d/App/App.swift), [Mesher.swift](file:///T:/Scan%203d/App/Mesher.swift)) | Đặt giới hạn gần `lo = 0.12 m` (`12 cm`, chặn đám mây nhiễu `8–12 cm`), giữ lọc nhiễu sâu `5 mm` và chạy `removeSmallIslands` (Union-Find giữ các khối chính) trước khi hiển thị 3D và xuất STL/OBJ. |
| **Auto-Marker 3D & Chế độ `Model tĩnh → No-Marker`** ([MarkerRelocalizer.swift](file:///T:/Scan%203d/App/MarkerRelocalizer.swift)) | Giữ Drost 4D PPF 12-bin góc + Keyframe đa góc trên `relocQueue` `.utility` (tối đa `140` mốc vàng, siết chốt `rms < 0.0020 && inlierRatio >= 0.45`). |
