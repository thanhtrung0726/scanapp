# Yêu Cầu & Lộ Trình Scan3D (TrueDepth iOS)

## Trạng thái hiện tại: Chuẩn bản mượt nhất (`efd34a0` + UI 3 trạng thái) + Tối ưu chống đứng hình 2–3s

Ứng dụng giữ **100% thuật toán quét, bám ICP và TSDF Surface Nets của bản mượt nhất `efd34a0`** (kèm UI 3 trạng thái và phím cứng âm lượng), đồng thời áp dụng gói tối ưu hiệu năng thuần kỹ thuật để loại bỏ hiện tượng đứng hình 2–3 giây trên iPhone XS Max:

| Thành phần | Thiết lập & tối ưu đang dùng |
|---|---|
| **TSDF & Surface Nets** ([Mesher.swift](file:///T:/Scan%203d/App/Mesher.swift)) | Lưới `192³` voxel `1.5 mm` (`28.8 cm`), `truncFront = 6 mm`, `truncBack = 3 mm`, `step = 1.2 mm`, tích lũy `min(240, oldW + wAdd)`, Taubin `0.40 / -0.42`. Tối ưu `makeSnapshot()` bằng copy từng hàng bộ nhớ (`update(from:count:)`), thay `Dictionary` `cellMap` thành mảng phẳng `[Int32]`, cấp phát trước `vertices`/`normals`/`indices` và bỏ tạo mảng tạm trong `emitQuad`. |
| **Bám vị trí Gyro + ICP** ([App.swift](file:///T:/Scan%203d/App/App.swift)) | CoreMotion + ICP point-to-plane coarse-to-fine (`0.035 -> 0.012 m`, `rms < 0.003`) nguyên bản `efd34a0` (không chặn `dAngle/dTrans`), `maxICPPoints = 25000`. Tối ưu hệ phương trình `6×7` dạng mảng phẳng `42` phần tử (không cấp phát mảng nhỏ trong vòng lặp), giới hạn tạo key mới cho `model` ở `220.000` (tránh rehash giữa lúc quét), dựng mesh live mỗi `15` frame (`~2 Hz`) và giữ `AROverlayView` ở `30 fps`. |
| **Giao diện & Phím âm lượng** ([App.swift](file:///T:/Scan%203d/App/App.swift)) | 3 trạng thái (`idle` -> `scanning` -> `finished`), phím Tăng/Giảm âm lượng, hộp thoại xác nhận `Xóa`, căn giữa model 3D, chỉ cập nhật `status` khi chuỗi đổi, và lưu ngầm `.ply` gốc ở chế độ `silent: true`. |
