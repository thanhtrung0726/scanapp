# Yêu Cầu & Lộ Trình Scan3D (TrueDepth iOS)

## Trạng thái hiện tại: Metal GPU tối ưu chống đứng 3s + Khung Crop ROI tự chọn vùng quét

| Thành phần | Kiến trúc GPU đang dùng |
|---|---|
| **Khung Crop vùng quét tùy chỉnh (`CropOverlayView` + `scanROI`)** ([App.swift](file:///T:/Scan%203d/App/App.swift)) | Ở màn hình chờ có thể kéo khung chữ nhật hoặc kéo 4 góc (có nút Đặt lại) để giới hạn đúng vật thể cần quét; hiển thị khung dẫn xanh lá khi đang quét và bỏ toàn bộ pixel ngoài vùng ROI khỏi Bilateral, mẫu ICP và TSDF. |
| **Chống đứng hình 3s (Giảm tải GPU ~20×)** ([TSDFKernels.metal](file:///T:/Scan%203d/App/TSDFKernels.metal), [MetalTSDF.swift](file:///T:/Scan%203d/App/MetalTSDF.swift)) | `integrateTSDF` chỉ chạy trên hộp bao chặt `minX...maxX, minY...maxY, minZ...maxZ` của frame hiện tại thay vì toàn bộ `11.2 triệu` voxel; gộp chung `integrateTSDF + raycastLive` vào **1 Command Buffer duy nhất** (`integrateAndRenderLive`), hạ `AROverlayView` xuống `15 fps`. |
| **Tăng độ bám tracking** ([TSDFKernels.metal](file:///T:/Scan%203d/App/TSDFKernels.metal), [App.swift](file:///T:/Scan%203d/App/App.swift)) | Hạ `stepEmpty = 1.2 * voxelSize` (`1.5 mm`) để tia raycast không bỏ sót mặt xiên; khi bám thường chỉ chạy `raycastICP` 1 lần ở `iter == 0` với bán kính bắt thô `4.5 cm`. |
| **Nền tảng Phương án B + Khóa vỏ `255` + Auto-Marker** ([TSDFKernels.metal](file:///T:/Scan%203d/App/TSDFKernels.metal), [MarkerRelocalizer.swift](file:///T:/Scan%203d/App/MarkerRelocalizer.swift)) | Bilateral `5×5` GPU, TSDF `224³ × 1.25 mm` khóa `weight == 255`, Live sáp xanh GPU không dùng Surface Nets lúc quét, Auto-Marker `180` mốc xác thực 2 frame, và giao `Scan3D.ipa` thẳng vào `Downloads`. |
