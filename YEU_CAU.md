# Yêu Cầu & Lộ Trình Scan3D (TrueDepth iOS)

## Trạng thái hiện tại: Phương án A — LUT Khử méo ống kính + Lọc Bilateral giữ cạnh sắc + Frame-to-Model TSDF Raycast ICP

| Thành phần | Kiến trúc đang dùng |
|---|---|
| **Khử méo ống kính TrueDepth (`rayLUTX/Y`)** ([App.swift](file:///T:/Scan%203d/App/App.swift)) | Nội suy `AVCameraCalibrationData.inverseLensDistortionLookupTable` và `lensDistortionCenter` 1 lần khi khởi tạo frame đầu tiên, triệt tiêu méo rìa ảnh ở cự ly gần `14–30 cm` để khép vòng 360° chính xác hơn. |
| **Lọc song phương `3×3` giữ cạnh sắc (`Bilateral Filter`)** ([App.swift](file:///T:/Scan%203d/App/App.swift)) | Lọc mượt nhiễu hạt IR trên mặt phẳng (`|dz| < 3 mm`, hàm trọng số không gian `4-2-1` × dải độ sâu) mà không làm nhòe rìa bậc hay bo tròn góc vuông trước khi tính pháp tuyến và tích hợp TSDF. |
| **Frame-to-Model TSDF Raycasting ICP** ([Mesher.swift](file:///T:/Scan%203d/App/Mesher.swift), [App.swift](file:///T:/Scan%203d/App/App.swift)) | Thay tập thô `icpCloud` bằng tia bắn trực tiếp xuyên khối TSDF (`raycast` nội suy cắt điểm không `sdf = 0` + pháp tuyến trilinear) ở độ phân giải `w/4 × h/4` (`O(1)` không phụ thuộc số điểm đã quét; chỉ fallback về `icpCloud` khi khởi tạo hoặc `wideCapture`). |
| **Khóa vỏ bề mặt (`weight == 255`) + Auto-Marker 2-frame** ([Mesher.swift](file:///T:/Scan%203d/App/Mesher.swift), [MarkerRelocalizer.swift](file:///T:/Scan%203d/App/MarkerRelocalizer.swift)) | Giữ nguyên TSDF `192³ × 1.5 mm` với khóa vĩnh viễn vỏ bề mặt (`totalW >= 250 && abs(newSdf) < 0.70`), Auto-Marker vàng tối đa `180` mốc có xác thực 2 frame liên tiếp, và packed `SCNGeometrySource` `Data` + giãn nhịp live mesh (`0.20s / 0.35s / 0.55s`). |
| **Tự động xuất `Scan3D.ipa` vào `Downloads`** ([build.yml](file:///T:/Scan%203d/.github/workflows/build.yml)) | Workflow giữ artifact `Scan3D-ipa` và cập nhật release `latest` chứa `Scan3D.ipa` để tải thẳng về `C:\Users\thanh\Downloads\Scan3D.ipa`. |
