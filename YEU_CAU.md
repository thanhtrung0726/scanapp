# Yêu Cầu & Lộ Trình Scan3D (TrueDepth iOS)

## Trạng thái hiện tại: Metal GPU + Crop ROI + Visual-Depth Relocalization (Ảnh thật FAST/rBRIEF + 3D Kabsch)

| Thành phần | Kiến trúc đang dùng |
|---|---|
| **Visual-Depth Relocalizer dùng ảnh thực tế (Y-plane)** ([MarkerRelocalizer.swift](file:///T:/Scan%203d/App/MarkerRelocalizer.swift), [App.swift](file:///T:/Scan%203d/App/App.swift)) | Đồng bộ `videoOutput` (kênh xám Y-plane) với `depthOutput` qua `AVCaptureDataOutputSynchronizer`, nhưng **chỉ trích đặc trưng ảnh trên Keyframe mới hoặc khi tìm lại góc** (0 ms phụ trội lúc quét bình thường, không làm nhiễu TSDF). Trích `120` góc **FAST-9 + Harris** gắn **rBRIEF 256-bit xoay bất biến** + tọa độ 3D thật (tối đa `60` Keyframe, `240` mốc vàng), khớp nhị phân + **3-Point Kabsch RANSAC** + tinh chỉnh SE(3) và xác thực 2 frame trước khi chốt pose mới. |
| **Khung Crop vùng quét tùy chỉnh (`CropOverlayView`)** ([App.swift](file:///T:/Scan%203d/App/App.swift)) | Kéo khung hoặc 4 góc trước khi bấm Quét (có nút Đặt lại), lọc cả Bilateral GPU, mẫu ICP, `integrateTSDF` và Visual Marker trong đúng vùng ROI. |
| **Metal GPU `224³ × 1.25 mm` chống đứng 3s & khóa vỏ `255`** ([TSDFKernels.metal](file:///T:/Scan%203d/App/TSDFKernels.metal), [MetalTSDF.swift](file:///T:/Scan%203d/App/MetalTSDF.swift)) | Bilateral `5×5` GPU, tích hợp TSDF giới hạn theo `fMinB...fMaxB` gộp chung `raycastLive` vào 1 CommandBuffer (`integrateAndRenderLive`), khóa cứng `weight == 255` khi `totalW >= 250 && abs(newSdf) < 0.70`, `raycastICP` $O(1)$ (`stepEmpty = 1.5 mm`), bấm Dừng mới trích Surface Nets `1.25 mm`. |
| **Tự động xuất `Scan3D.ipa` vào `Downloads`** ([build.yml](file:///T:/Scan%203d/.github/workflows/build.yml)) | Build tự động và tải thẳng `Scan3D.ipa` về `C:\Users\thanh\Downloads\Scan3D.ipa`. |
