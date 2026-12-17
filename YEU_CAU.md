# Yêu Cầu & Lộ Trình Scan3D (TrueDepth iOS)

## Trạng thái hiện tại: Điểm ngọt TrueDepth (`stride 3` + Khóa `1.5s` + Live liền khối mịn)

| Thành phần | Kiến trúc đang dùng |
|---|---|
| **Lấy mẫu điểm ngọt TrueDepth (`stride 3`)** ([App.swift](file:///T:/Scan%203d/App/App.swift)) | Giảm mật độ lấy mẫu xuống cách `3` pixel (~`1.5 mm` ở cự ly `20–30 cm`, khớp 1:1 với lưới TSDF) giúp giảm >2× tải CPU/nhiệt. Lọc nhảy độ sâu `< 4.5 mm`, góc nghiêng `cosθ > 0.38` (~67.7°) và ngưỡng gần `14 cm` để cắt rìa nhiễu IR. |
| **Khóa voxel cố định sau 1.5 giây (`firstSeenTick`)** ([Mesher.swift](file:///T:/Scan%203d/App/Mesher.swift)) | Bước dọc tia `step = 1.5 mm`, giữ dải gọt nhiễu `-6 mm` đến `+3 mm`. Voxel được tích lũy tối đa `weight = 180` trong cửa sổ **1.5 giây** (`lockDurationTicks = 15`), sau đó đạt `oldW >= 45.0` sẽ bị khóa cứng (`65535`) — đủ khử nhiễu hạt nhưng khóa kịp trước khi trôi tay/bo cạnh. |
| **Live mesh liền khối mịn + Tracking O(1)** ([App.swift](file:///T:/Scan%203d/App/App.swift), [Mesher.swift](file:///T:/Scan%203d/App/Mesher.swift)) | Dựng toàn khối thống nhất từ `makeSnapshot()` (`minWeight = 12`, Taubin `0.40 / -0.42`) mỗi `0.16s` (tự giãn `0.30s / 0.50s` khi máy nóng); ICP lấy mẫu `by: 2` trên `icpBuckets` `216 + 1` khối giữ nguyên mật độ bám, `fuse` ghi `model` mỗi `4` frame tốt. |
| **Tự động xuất `Scan3D.ipa` vào `Downloads`** ([build.yml](file:///T:/Scan%203d/.github/workflows/build.yml)) | Workflow giữ artifact `Scan3D-ipa` và cập nhật release `latest` chứa `Scan3D.ipa` để tải thẳng về `C:\Users\thanh\Downloads\Scan3D.ipa`. |
