# Yêu Cầu & Lộ Trình Phát Triển Scan3D (TrueDepth iOS)

Mục tiêu cốt lõi: quét 3D vật thể 5–30 cm bằng TrueDepth (iPhone XS Max) cho thiết kế ngược; ưu tiên **bề mặt mịn như sáp**, **độ chính xác dưới 1 mm** (độ chính xác vị trí bề mặt, đạt được nhờ lấy trung bình nhiều khung), **bám model chắc**, không texture.

---

## Nguyên Lý Vật Lý & Hệ Quả Thiết Kế (v10)

| Sự thật về TrueDepth | Hệ quả sai lầm ở bản cũ | Cách làm đúng ở v10 |
|---|---|---|
| ~30.000 chấm IR, bản đồ 640×480 được **nội suy** -> độ phân giải thật ≈ 1.5 mm | Lưới mịn 0.95–1.25 mm (Lần 2) chỉ lưu thêm **nhiễu** -> gồ ghề | Giữ **1.5 mm**; độ chính xác < 1 mm đến từ lấy trung bình, không phải từ voxel nhỏ |
| Nhiễu ngẫu nhiên mỗi khung 0.5–1.5 mm, tăng theo khoảng cách (~z²) | Sửa đè khi lệch ≥ 0.5 mm = ngưỡng **bằng đúng mức nhiễu** -> thay lớp mịn bằng lớp nhiễu | Trọng số theo `cos²θ` và `(0.30/z)²`; chỉ tin quan sát đủ nhiều & đồng thuận |
| Trung bình N khung giảm nhiễu √N, nhưng **sai số pose** gây bóng ma/gờ | Tích hợp mọi khung, kể cả lúc tay quét nhanh/ICP kém | **Chỉ tích hợp khung chất lượng cao**: RMS < 2.0 mm, trùng khớp mô hình ≥ 15%, tốc độ < 0.02 rad & 8 mm / khung |
| Lấy mẫu TSDF lệch tâm voxel + chiếu theo tia -> nhiễu hình học ~0.4 mm | Mặt gợn "vỏ cam" | Khoảng cách **chính xác từ nút lưới tới mặt phẳng tiếp tuyến** của từng điểm |
| Voxel cập nhật mãi -> cuốn chiếu ghi đè (nhòe, nhắm mắt là mesh nhắm theo) | Bề mặt đã quét vẫn đổi | **Khóa theo đồng thuận**: ≥ 4 khung độc lập cho cùng giá trị (độ lệch chuẩn ≤ 0.55 mm; hoặc ≥ 8 khung ≤ 0.9 mm; hoặc ≥ 14 khung) -> khóa vĩnh viễn |

## Quy Trình 1 Lần Quét Duy Nhất (3 Trạng Thái)
1. **Quét**: slider độ sâu `200–500 mm` (mặc định `400`) + nút Quét / nút âm lượng. Trong lúc quét, mesh **xanh đậm = đã khóa**, **xanh nhạt = còn đang gom dữ liệu** (biết chỗ nào cần dừng tay lâu hơn); % khóa hiển thị ở dòng trạng thái.
2. **Dừng**: dựng mesh cuối (Taubin 3 vòng, lọc bụi), model view 3D, nút `Xuất file`, `Xóa` (xác nhận Xóa/Không), `Quét tiếp`.
3. **Quét tiếp**: chạy tiếp trên **cùng khối TSDF**, chỉ lấp vùng chưa khóa; vùng đã khóa **không bao giờ bị ghi đè**. Tự khớp lại bằng marker vàng.

## Bám Model
- ICP chiếu lại 4 bước, mốc 3 mm bất biến tối đa 90.000 điểm.
- **Marker vàng tự tạo** (`AutoMarker.swift`, Point-Pair Feature 4D) giúp tự mapping từ mọi góc xoay ngẫu nhiên, cứu bám ngay trong frame; khi mất bám `≥ 3` khung -> reset về `0` rồi tự khớp lại tức thì.
- Quá xa `> 40 cm`: cảnh báo cam nhưng **vẫn giữ bám** (dùng `trackSamples ≤ 65 cm`), không tích hợp dữ liệu xa vào mesh.
