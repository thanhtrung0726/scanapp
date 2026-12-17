# Yêu Cầu & Lộ Trình Scan3D (TrueDepth iOS)

## Trạng thái hiện tại: Workflow máy scan IR + Đen Trắng (Khóa thống kê thông minh + Hybrid ICP + Bám >100k điểm O(1))

Bản cập nhật tái cấu trúc thuật toán quét theo đúng quy trình máy scan 3D chuyên nghiệp để giải quyết đồng thời 3 mục tiêu: **khóa mesh hợp lý**, **bám siêu sát trên bề mặt trơn** và **không lag / mất bám khi vượt 100k điểm**:

| Thành phần | Kiến trúc chuyên dụng đang dùng |
|---|---|
| **Khóa voxel thống kê thông minh (`stable`)** ([Mesher.swift](file:///T:/Scan%203d/App/Mesher.swift)) | Voxel không bị khóa mù sau 0.4s mà chỉ khóa (`stable == 250`) khi đã tích lũy nền `oldW >= 40` và được đo trực diện (`cosθ > 0.60`) **18 lần liên tiếp có sai lệch `< 0.5 mm`** (`abs(tsdf - oldSdf) < 0.08`). Vùng lệch lớn (`> 0.16`) tự bị trừ điểm ổn định để tia mới tiếp tục gọt sạch mảng thừa. |
| **Hybrid Colored ICP (Đen Trắng Y-plane + Chiều sâu IR)** ([App.swift](file:///T:/Scan%203d/App/App.swift)) | Đồng bộ phần cứng Video Y-plane 8-bit đen-trắng với Depth ở cùng timestamp qua `AVCaptureDataOutputSynchronizer`. Bổ sung phương trình quang độ **tiếp tuyến bề mặt** (`gTan ⟂ m.n`) ở các vòng tinh chỉnh `iter >= 2`, khóa trượt ngang trên bề mặt trơn cong mà không làm sai lệch chiều sâu. |
| **Tracking `icpBuckets` O(1) chống lag >100k điểm** ([App.swift](file:///T:/Scan%203d/App/App.swift)) | Chia đám mây tham chiếu `3 mm` (`40,000` điểm) thành `216` khối `4.8 cm` + `1` khối tràn, cắt vùng nhìn (frustum culling) theo khối và loại mặt quay lưng (`back-face culling`), kèm giảm ghi `Dictionary` `model` xuống mỗi `3` frame tốt (`stride 2`) giúp giữ 30 fps mượt khi quét dài. |
| **Live Dirty-Chunk `32³` Halo 4 + Lọc mảnh rác** ([Mesher.swift](file:///T:/Scan%203d/App/Mesher.swift), [MarkerRelocalizer.swift](file:///T:/Scan%203d/App/MarkerRelocalizer.swift)) | Giữ live `32³` (`maxCount: 6`, `0.14s`), halo `4` voxel Taubin `0.40 / -0.42`, lọc mảng rác bằng `removeSmallIslands`, ngưỡng gần `12 cm` và Auto-Marker PPF 12-bin + Keyframe trên `relocQueue`. |
