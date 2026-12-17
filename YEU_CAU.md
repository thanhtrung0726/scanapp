# Yêu Cầu & Lộ Trình Scan3D (TrueDepth iOS)

## Trạng thái hiện tại: Khóa mesh 3 giây + Live liền khối mịn + IR Point-to-Plane O(1)

| Thành phần | Kiến trúc đang dùng |
|---|---|
| **Khóa voxel cố định sau 3 giây (`firstSeenTick`)** ([Mesher.swift](file:///T:/Scan%203d/App/Mesher.swift)) | Voxel `1.5 mm` được gán mốc thời gian ngay khi đạt ngưỡng bề mặt (`newW >= 12`, `abs(newSdf) < 0.85`). Sau đúng **3.0 giây** (`lockDurationTicks = 30`) và đủ độ tin cậy (`oldW >= 36.0`), voxel bị khóa cứng (`lockedSentinel = 65535`), giữ chắc hình khối đã quét mà không bị trôi hay ghi đè. |
| **Live mesh liền khối (không chia mảng)** ([App.swift](file:///T:/Scan%203d/App/App.swift), [Mesher.swift](file:///T:/Scan%203d/App/Mesher.swift)) | Dựng toàn khối thống nhất từ `makeSnapshot()` (`minWeight = 12`, `smoothPasses = 1` Taubin `0.40 / -0.42`) với chu kỳ `0.18s` (tự giãn lên `0.32s / 0.55s` khi máy nóng) lên trực tiếp `modelNode`, cho bề mặt xanh lá mịn liền mạch như sáp, không còn đường ghép chunk. |
| **Tracking IR thuần Point-to-Plane O(1)** ([App.swift](file:///T:/Scan%203d/App/App.swift)) | Dùng thuần chiều sâu IR TrueDepth với ngưỡng gần `14 cm`, lọc nhảy độ sâu `< 5 mm` và góc nghiêng. Đám mây tham chiếu `3 mm` (`40,000` điểm) chia `216 + 1` khối `icpBuckets` có frustum & back-face culling; giảm ghi `model` xuống mỗi `3` frame tốt (`stride 2`) giúp không lag quá 100k điểm. |
| **Tự động xuất `Scan3D.ipa` vào `Downloads`** ([build.yml](file:///T:/Scan%203d/.github/workflows/build.yml)) | Workflow giữ artifact `Scan3D-ipa` và cập nhật release `latest` chứa `Scan3D.ipa` để tải thẳng về `C:\Users\thanh\Downloads\Scan3D.ipa`. |
