# Yêu Cầu & Lộ Trình Scan3D (TrueDepth iOS)

## Trạng thái hiện tại: Quy về chuẩn bản mượt nhất (`efd34a0` + UI 3 trạng thái)

Ứng dụng đã được khôi phục hoàn toàn về đúng logic quét, bám vị trí và tạo lưới sáp xanh TSDF mượt nhất của mốc `efd34a0`, loại bỏ các thử nghiệm phức tạp gây nặng máy/lỗi bám (quét 2 lần, `AutoMarker.swift`, khóa thống kê `v10`/`v11`, và chốt chặn `dAngle/dTrans` trong ICP).

| Thành phần | Thiết lập chuẩn đang dùng |
|---|---|
| **TSDF & Surface Nets** ([Mesher.swift](file:///T:/Scan%203d/App/Mesher.swift)) | Lưới `192³`, voxel `1.5 mm` (`28.8 cm`), `truncFront = 6 mm`, `truncBack = 3 mm`, `step = 1.2 mm`; trọng số góc nhìn `wAdd = max(1.5, 10 * cos²θ)` tích lũy `min(240, oldW + wAdd)` giúp bề mặt tự cứng sau ~1 giây; Surface Nets + Taubin không co ngót (`0.40 / -0.42`, `minWeight = 12`, live `1` pass mỗi 6 frame, dừng `2` pass). |
| **Bám vị trí Gyro + ICP** ([App.swift](file:///T:/Scan%203d/App/App.swift)) | Dự đoán góc xoay bằng CoreMotion + ICP point-to-plane coarse-to-fine (`0.035 -> 0.012 m`, `stride 4`, `count > 100`, `rms < 0.003`); bỏ chốt chặn `dAngle/dTrans` để dễ tự bắt lại khi đưa vật về góc cũ; đám mây tham chiếu 3 mm giới hạn `25.000` điểm giúp giữ mượt 30 fps mà vẫn phủ kín 360°. |
| **Giao diện & Tiện ích** ([App.swift](file:///T:/Scan%203d/App/App.swift)) | 3 trạng thái gọn gàng (`idle` chỉ có thanh độ sâu `200–800 mm` + `Quét`; `scanning` chỉ có `Dừng`; `finished` hiển thị model 3D căn giữa + `Xuất file` STL/OBJ/PLY/XYZ/ASC + `Xóa` có hộp thoại xác nhận Có/Không), hỗ trợ phím cứng Tăng/Giảm âm lượng để Quét/Dừng và lưu ngầm file `.ply` gốc (`silent: true`) không làm nhảy giao diện. |
