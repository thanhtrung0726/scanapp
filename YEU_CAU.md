# Yêu Cầu & Lộ Trình Scan3D (TrueDepth iOS)

## Trạng thái hiện tại: Chế độ `Model tĩnh → No-Marker` (Marker Ảo Drost PPF + Quét < 20 cm)

| Thành phần | Thiết lập & nâng cấp hiện tại |
|---|---|
| **Cấu trúc chế độ 2×2** ([App.swift](file:///T:/Scan%203d/App/App.swift)) | Chọn riêng `Model tĩnh` / `Bàn xoay` và `No-Marker` / `Marker`. Hiện kích hoạt hoàn chỉnh **`Model tĩnh • No-Marker`**; 3 tổ hợp còn lại hiển thị sẵn trên UI để mở rộng ở các bản kế tiếp. |
| **Quét gần < 20 cm & Dựng lưới mượt** ([App.swift](file:///T:/Scan%203d/App/App.swift), [Mesher.swift](file:///T:/Scan%203d/App/Mesher.swift)) | Hạ `lo = 0.06` (thanh độ sâu `120–800 mm`), nới ngưỡng nhảy lân cận `8 mm`, `samples > 120`, `align` `count > 60`; dựng lưới live theo thời gian thực `0.25s` (~4 lần/giây) và tái sử dụng bộ đệm `meshCellMap` bằng `memset` để tránh cấp phát/giải phóng 28 MB RAM gây đứng hình. |
| **Tạo Marker Ảo & Tái Bám Mọi Góc** ([MarkerRelocalizer.swift](file:///T:/Scan%203d/App/MarkerRelocalizer.swift)) | Tự chọn lọc marker 3D ảo trên bề mặt đã quét (ưu tiên gờ/góc/đỉnh cong `salience ≥ 0.08` cách `12 mm` + phủ đều `18 mm`, tối đa `220` mốc, khóa sau `3` lần quan sát và chấm màu vàng lên lưới); định vị toàn cục 6-DoF bất biến góc xoay & khoảng cách bằng bỏ phiếu Hough Drost 4D PPF (`32,768` bucket, `24` bin góc xoắn `α`) + kiểm chứng đồng thuận bề mặt `8 mm` + ICP hội tụ rộng (`wideCapture`). |
| **TSDF & Surface Nets chuẩn `efd34a0`** ([Mesher.swift](file:///T:/Scan%203d/App/Mesher.swift)) | Giữ nguyên lưới `192³`, voxel `1.5 mm`, `truncFront = 6 mm`, `truncBack = 3 mm`, tích lũy `min(240, oldW + wAdd)` và Taubin `0.40 / -0.42`. |
