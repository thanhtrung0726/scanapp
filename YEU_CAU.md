# Yêu Cầu & Lộ Trình Scan3D (TrueDepth iOS)

## Trạng thái hiện tại: Phương án B — Kiến trúc Metal GPU Compute (Chuẩn EM3D / KinectFusion)

| Thành phần | Kiến trúc GPU đang dùng |
|---|---|
| **Lọc Bilateral `5×5` trên GPU Metal** ([TSDFKernels.metal](file:///T:/Scan%203d/App/TSDFKernels.metal), [MetalTSDF.swift](file:///T:/Scan%203d/App/MetalTSDF.swift)) | Lọc mịn nhiễu hạt IR trên toàn bộ khung depth (`bilateralFilterDepth`, `|dz| < 3 mm`) bảo toàn cạnh vuông sắc nét mà không tốn CPU. |
| **Tích hợp TSDF GPU `224³ × 1.25 mm` + Khóa vỏ `255`** ([TSDFKernels.metal](file:///T:/Scan%203d/App/TSDFKernels.metal), [MetalTSDF.swift](file:///T:/Scan%203d/App/MetalTSDF.swift)) | Chiếu thuận qua `lensDistortionLookupTable` trực tiếp trên GPU (`integrateTSDF`), tích hợp song song toàn bộ `224³` voxel độ phân giải `1.25 mm`; tự chốt `weight == 255` khi `totalW >= 250 && abs(newSdf) < 0.70` để mesh đã quét không bị biến đổi. |
| **GPU Frame-to-Model Raycast ICP & Live sáp xanh 30 fps** ([TSDFKernels.metal](file:///T:/Scan%203d/App/TSDFKernels.metal), [App.swift](file:///T:/Scan%203d/App/App.swift)) | `raycastICP` tạo bản đồ tham chiếu `O(1)` cho ICP; `raycastLive` dựng lớp sáp xanh mờ `BGRA` theo đúng `rayLUT` mỗi frame — bỏ hoàn toàn việc trích lưới CPU trong lúc quét để máy mát và mượt chuẩn EM3D. Chỉ khi bấm **Dừng** mới trích `Surface Nets` `1.25 mm` + `removeSmallIslands` 1 lần duy nhất. |
| **Auto-Marker 3D & Relocalize 2-frame chống nhảy sai** ([MarkerRelocalizer.swift](file:///T:/Scan%203d/App/MarkerRelocalizer.swift), [App.swift](file:///T:/Scan%203d/App/App.swift)) | Giữ nguyên tối đa `180` mốc vàng tự động (PPF 12-bin + Keyframe, siết `dot > 0.68`, `cons.ratio >= 0.35/0.38`) với xác thực ICP khắt khe **2 frame liên tiếp**. |
| **Tự động xuất `Scan3D.ipa` vào `Downloads`** ([build.yml](file:///T:/Scan%203d/.github/workflows/build.yml)) | Workflow giữ artifact `Scan3D-ipa` và cập nhật release `latest` chứa `Scan3D.ipa` để tải thẳng về `C:\Users\thanh\Downloads\Scan3D.ipa`. |
