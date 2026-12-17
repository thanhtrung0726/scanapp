# Yêu Cầu & Lộ Trình Scan3D (TrueDepth iOS)

## Trạng thái hiện tại: Live cực mượt 30fps (`3.0 mm`) + File gốc siêu nét `1.0 mm` (`256³`)

Bản cập nhật tối ưu toàn diện luồng quét trực tiếp để đạt độ mượt như bản mượt nhất `efd34a0`, không lag hay đứng hình khi đưa vật vào sát camera, đồng thời giữ nguyên chất lượng file xuất `1.0 mm`:

| Thành phần | Thiết lập đang dùng |
|---|---|
| **Lưới live `3.0 mm` mượt tức thì** ([Mesher.swift](file:///T:/Scan%203d/App/Mesher.swift), [App.swift](file:///T:/Scan%203d/App/App.swift)) | Dùng `makeSnapshot(stride: 3)` (`3.0 mm`, `minWeight = 6`, Taubin `1` pass, `truncBack = 3.5 mm`) chỉ mất ~10–15 ms, cập nhật tới ~6 lần/giây (`0.16s` / `0.35s` / `0.75s` tùy `thermalState`) trên `meshQueue` `.userInitiated`, dùng chung material `.blinn` và `SCNTransaction` chống nháy. |
| **Lưới gốc `1.0 mm` siêu nét** ([Mesher.swift](file:///T:/Scan%203d/App/Mesher.swift), [App.swift](file:///T:/Scan%203d/App/App.swift)) | Vẫn tích hợp trực tiếp ở 30 fps vào lưới TSDF gốc `256³ × 1.0 mm` (`truncFront = 5 mm`, `truncBack = 3.5 mm`, `step = 0.9 mm`) bằng cơ chế **bắn tia xen kẽ tối đa 6.000 tia/frame** (`offset` xoay vòng phủ kín 100% bề mặt). Khi bấm **Dừng**, trích **1 lần duy nhất** ở `stride: 1` (`1.0 mm`, `minWeight = 10`, Taubin `2` pass) cho xem 3D và xuất STL/OBJ. |
| **Ổn định 30 fps ở mọi cự ly (< 20 cm)** ([App.swift](file:///T:/Scan%203d/App/App.swift)) | Tự điều chỉnh bước lấy mẫu ICP (`~1.200` điểm/vòng lặp), `fuse` (`~4.000` điểm/frame xen kẽ), `maxICPPoints = 20000`, tắt MSAA và giới hạn `contentScaleFactor <= 2.0`. |
| **Chế độ `Model tĩnh → No-Marker` & Auto-Marker 3D** ([MarkerRelocalizer.swift](file:///T:/Scan%203d/App/MarkerRelocalizer.swift)) | Chạy trên `relocQueue` `.utility`, dừng gom cụm khi đạt `140` mốc khóa vàng nổi bật, giữ Drost 4D PPF 12-bin góc + Keyframe đa góc xoay. |
