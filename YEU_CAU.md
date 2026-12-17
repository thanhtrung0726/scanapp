# Yêu Cầu & Lộ Trình Scan3D (TrueDepth iOS)

## Trạng thái hiện tại: Chế độ `Model tĩnh → No-Marker` (Auto-Marker 3D + Bám lại mọi góc ngẫu nhiên + Quét dưới 20cm)

Ứng dụng giữ nguyên thuật toán TSDF & ICP mượt của `efd34a0`, mở rộng thành **4 chế độ quét** (ưu tiên chạy đầy đủ **Model tĩnh → No-Marker**, 3 chế độ còn lại hiển thị khung sẵn chờ cập nhật tiếp theo) và sửa triệt để lỗi đứng hình / không nhận điểm ở cự ly gần:

| Thành phần | Thiết lập & nâng cấp hiện tại |
|---|---|
| **4 Chế độ quét** ([App.swift](file:///T:/Scan%203d/App/App.swift)) | Chọn `Model tĩnh` / `Bàn xoay` và `No-Marker` / `Marker` ngay màn hình chờ (`idle`); `Model tĩnh → No-Marker` hoạt động đầy đủ, 3 tổ hợp còn lại hiển thị thông báo chờ bản tiếp theo. |
| **Quét sát dưới 20 cm & Hết đứng hình** ([App.swift](file:///T:/Scan%203d/App/App.swift), [Mesher.swift](file:///T:/Scan%203d/App/Mesher.swift)) | Mở `lo = 0.06 m` (6 cm), thanh trượt độ sâu `120–800 mm`, nới ngưỡng lọc dốc độ sâu lên `0.008 m`, `samples.count > 150`, `minPairs = 50`. Dựng lưới live **theo thời gian** (`>= 0.25 s` + chỉ khi có dữ liệu mới `hasNewTSDFData`) và tái sử dụng `meshCellMap` bằng `memset` để không cấp phát lại bộ nhớ. |
| **Auto-Marker 3D & Tự bám lại mọi góc ngẫu nhiên** ([MarkerRelocalizer.swift](file:///T:/Scan%203d/App/MarkerRelocalizer.swift)) | Chạy hoàn toàn bất đồng bộ trên hàng đợi riêng `relocQueue` (không làm khựng luồng camera). Tự chọn tối đa `200` auto-marker ưu tiên gờ/góc/đỉnh nổi bật (`salience >= 0.07`, cách `>= 12 mm`) + phủ đều (`>= 18 mm`), hiển thị chấm vàng nổi bật trên lưới xanh. Kết hợp **Drost 4D PPF Hough Voting 12-bin góc (`15°/bin`, `5 mm/bin`)** và **Keyframe đa góc xoay (`0° / ±90° / 180°`)** + kiểm chứng đồng thuận `7 mm` rồi tinh chỉnh lại bằng ICP rộng (`wideCapture`). |
