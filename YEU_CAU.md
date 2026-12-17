# Yêu Cầu & Lộ Trình Phát Triển Scan3D (TrueDepth iOS)

Mục tiêu cốt lõi: Ứng dụng quét 3D cho iPhone XS Max (camera TrueDepth) dùng cho thiết kế ngược (reverse engineering) vật thể 5–30 cm, ưu tiên **độ chính xác dưới 1 mm**, bề mặt **mịn như sáp đất nặn** (không áp texture màu), **bám model cực chắc**, tự tạo **marker 3D màu vàng không cần dán giấy** để tự khớp từ mọi góc xoay ngẫu nhiên.

---

## Kiến Trúc Hiện Tại (v9 — Marker 3D Vàng Tự Động + ICP 4 Bước Chiếu Lại + Quét 2 Lần Khóa Cứng)

### 1. Hệ Thống Marker 3D Vàng Tự Tạo (`App/AutoMarker.swift`)
- **Không cần dán marker vật lý**: trong quá trình quét, `AutoMarkerTracker` tự trích xuất các điểm đặc trưng hình học 3D bất biến theo góc xoay (góc, gờ, đỉnh cong, hốc lõm) thông qua độ cong có dấu `curvMm` 8 lân cận và độ tản pháp tuyến `spread`, tự loại bỏ mặt bàn/tường phẳng.
- **Hiển thị trực quan màu vàng**: tích hợp và khóa tới `220` marker cách đều tối thiểu `10 mm` trực tiếp trên lưới sáp xanh dưới dạng các **chấm sáng màu vàng** (`markerNode`), tắt tự động khi hoàn tất để giữ view 3D sáp xanh thuần sạch sẽ.
- **Định vị 6-DoF toàn cục bằng Point-Pair Feature (`ppfTable`)**: lập bảng băm 4 chiều `(khoảng cách, ∠(n1, u), ∠(n2, u), ∠(n1, n2))` cho các cặp marker đã khóa (`hits ≥ 3`). Khi bạn xoay vật ngẫu nhiên trước camera hoặc vừa chuyển sang Lần 2 / vừa mất bám, chỉ cần thấy `3–4` chấm vàng là máy tự giải ma trận `(R, t)` và snap bám khít ngay lập tức mà không phụ thuộc con quay.

### 2. ICP 4 Bước Chiếu Lại & Cứu Bám Tức Thì (`App/App.swift`)
- `align()` chiếu lại `projectICP` tới **4 bước (`iter = 0, 2, 4, 6`)**, cho phép tra lân cận 4 ô và góc pháp tuyến rộng (`dot > 0.50`) ở 2 vòng thô đầu để tăng lực hút bám liên tục khi xoay nhanh, sau đó siết chặt `ref[idx]` & `dot > 0.65` ở 6 vòng tinh.
- **Cứu bám trong 1 frame**: ngay khi ICP thường hụt ở 1 frame (xoay vật quá nhanh), máy gọi `markerTracker.estimatePoses` để cứu pose ngay lập tức trước khi phải reset.

### 3. Quét 2 Lần Khóa Cứng & Sửa Đè `≥ 0.5 mm` (`App/Mesher.swift`)
- **Lần 1 (`192³ × 1.5 mm`, lõi `efd34a0`)**: khóa cứng voxel khi đạt `weight = 160` (~0.5–0.6s trực diện) để phần sáp xanh đã quét không bao giờ biến dạng khi nhắm mắt hay xoay lâu.
- **Lần 2 (`232³ × 0.95–1.25 mm`, `≤ 400 mm`)**: tách riêng `fineSdf` / `fineWeight`, tự động **sửa đè 100%** vùng lệch `≥ 0.5 mm` rồi khóa cứng ở `160`; hỗ trợ `Quét Bồi Mịn`, reset về 0 tự bắt lại, nút âm lượng +/-, xác nhận Xóa Yes/No, xuất `STL/OBJ/PLY/XYZ/ASC`.
