# Yêu Cầu & Lộ Trình Scan3D (TrueDepth iOS)

## Trạng thái hiện tại: Live Dirty-Chunk `32³` (`10 Hz`, quét đến đâu xanh đến đó) + File gốc mịn sáp `1.5 mm` (`Taubin × 3`)

Bản cập nhật giải quyết triệt để hai vấn đề: **live mượt tức thì đúng nơi đang quét** và **file xuất hết sần sùi, mịn như sáp**:

| Thành phần | Thiết lập & kiến trúc đang dùng |
|---|---|
| **Live Dirty-Chunk `32³` (10 Hz)** ([Mesher.swift](file:///T:/Scan%203d/App/Mesher.swift), [App.swift](file:///T:/Scan%203d/App/App.swift)) | Lưới `192³ × 1.5 mm` chia thành `6 × 6 × 6 = 216` khối `32³`. Chỉ khối vừa tích hợp (`oldW < 240`) mới được đánh dấu bẩn; mỗi `0.10 s` (`0.22 s` / `0.45 s` nếu nóng) chỉ trích tối đa `6` khối bẩn (`minWeight = 8`, `smoothPasses = 0` dùng gradient TSDF) rồi cập nhật riêng từng `SCNNode` trong `chunkContainer` bằng `SCNTransaction`. Khối đã quét đủ (`weight == 240`) tự khóa cứng và đứng yên 0% CPU. |
| **File gốc mịn sáp hết sần** ([Mesher.swift](file:///T:/Scan%203d/App/Mesher.swift), [App.swift](file:///T:/Scan%203d/App/App.swift)) | Trở về chuẩn quang học TrueDepth `192³ × 1.5 mm` (không bắt nhiễu hạt IR gây sần như `1.0 mm`, tiết kiệm 2.4× RAM), tích hợp 30 fps xen kẽ tối đa `8.000` tia/frame. Khi bấm **Dừng**, xóa các khối rời và trích **1 lưới liền khối duy nhất** với `minWeight = 12` và **`3` pass Taubin không co ngót (`0.42 / -0.44`)**. |
| **Chế độ `Model tĩnh → No-Marker` & Auto-Marker** ([MarkerRelocalizer.swift](file:///T:/Scan%203d/App/MarkerRelocalizer.swift)) | Hỗ trợ quét sát dưới `20 cm` (`lo = 0.06 m`, `120–800 mm`), Drost 4D PPF 12-bin góc + Keyframe đa góc xoay trên `relocQueue` `.utility` (tối đa `140` mốc vàng). |
