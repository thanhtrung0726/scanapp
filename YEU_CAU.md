# Tổng hợp Yêu cầu & Lộ trình Cải thiện Scan3D

**Mốc chuẩn vàng (Golden Baseline)**: Commit `ed2648b` (tag `v3-dual-1mm`, GitHub Actions run `49871462759`) là bản đã kiểm chứng thực tế **mượt nhất và chính xác nhất**. Mọi cải tiến tiếp theo phải sửa trực tiếp (phẫu thuật) trên `ed2648b`, không viết lại kiến trúc lõi của nó.

---

## 1. Mục tiêu & Phần cứng
- **Thiết bị**: iPhone XS Max (camera trước **TrueDepth**), build qua **GitHub Actions** (`macos-15-intel` + `xcodegen`), cài qua **Sideloadly** trên Windows.
- **Đối tượng quét**: Vật thể 5–30 cm phục vụ thiết kế ngược (Geomagic Design X / CAD / in 3D).
- **Ưu tiên số 1**: Độ chính xác bề mặt **dưới 1 mm**, giữ nét góc cạnh, nhưng lúc quét vẫn mượt 30fps như EM3D.

## 2. Yêu cầu giao diện & Thao tác đã chốt
1. **Tập trung chế độ `Model tĩnh`** (ẩn thanh chọn Bàn xoay ở màn hình chính để thao tác gọn nhất).
2. **Giao diện 3 trạng thái**:
   - **Chờ quét**: Camera màu + lớp phủ điểm xanh lá xem trước, chỉ giữ 1 thanh chỉnh **`Độ sâu` (200–800 mm)** và nút **`Quét`**.
   - **Đang quét**: Camera màu + lớp phủ mesh sáp xanh mịn (không áp texture), chỉ giữ nút **`Dừng`**.
   - **Quét xong**: Tự chuyển thẳng sang **Model View 3D** (tâm xoay đặt ngay giữa vật thể), có menu **`Xuất file`** (`STL`, `OBJ`, `PLY nhị phân`, `PLY chữ`, `XYZ`, `ASC`), tự lưu `goc_*.ply`, và nút **`Xóa`** có hộp thoại xác nhận **Xóa / Không**.
3. **Phím cứng**: Bấm nút **Tăng / Giảm âm lượng** để bắt đầu **Quét** hoặc **Dừng**.

## 3. Nhật ký bài học thực nghiệm (Tránh lặp lại lỗi)
| Phiên bản | Trạng thái | Nguyên nhân kỹ thuật |
| :--- | :--- | :--- |
| **`ed2648b` (`v3-dual-1mm`)** | **Mượt nhất & chính xác nhất** | Dùng `LensRectifier` + lọc bilateral + pháp tuyến 1-phía ở `stride = 2` + Sparse Block TSDF `1.0 mm`. Còn 2 điểm cần sửa: chạm trần ~135k điểm (`icpCloud < 15000`, `maxBlocks = 16000`) và góc vuông `1.5 mm` hơi bị bo tròn. |
| **`f86a4ca`** | Lag & nát mesh | Đổi sang `stride = 1` trên luồng camera và bỏ lọc bilateral làm nghẽn CPU & khuếch đại nhiễu pháp tuyến. |
| **`d3edb5c`** | Kém chính xác hơn `ed2648b` | Bỏ `LensRectifier` và bỏ Sparse TSDF `1.0 mm` làm giảm độ khớp hình học. |

## 4. Cải tiến phẫu thuật trên `ed2648b` (Bản `v3.1`)
1. **Giữ nguyên 100% pipeline mượt của `ed2648b`**:
   - Giữ nguyên `AVCaptureDataOutputSynchronizer`, `LensRectifier`, lấy mẫu `stride = 2`, và lưới live `step = 2` lúc đang quét.
2. **Gỡ trần 130k–140k điểm** (`App/App.swift`, `App/Mesher.swift`):
   - Nâng `TSDFMesher.maxBlocks` từ `16.000 -> 48.000` (hỗ trợ > 500k điểm).
   - Chuyển `icpCloud` thành **Ring Buffer 45.000 điểm** xoay vòng (không bao giờ ngừng nhận vùng quét mới) + `back-face culling` trong ICP để giữ tốc độ `< 2 ms`.
   - Cấp phát trước `model.reserveCapacity(262144)` để tránh khựng khi băm lại từ điển tại 131k điểm.
3. **Giữ nét góc vuông `1.5 mm` không bị bo fillet** (`App/App.swift`, `App/Mesher.swift`):
   - Thu hẹp bán kính lọc bilateral từ `6.0 mm -> 2.8 mm` (`dz / 0.0028`, ngưỡng `0.008`) để không làm nhòe qua bậc vuông `1.5 mm`.
   - Thu gọn dải sau bề mặt `truncBack` `2.5 mm -> 2.0 mm` (`truncFront = 4.0 mm`).
   - **Chỉ khi bấm `Dừng` (`step == 1`)**: chạy **QEF ổn định** (`reg = 0.25`, kẹp `[0.10, 0.90]^3`) + làm mượt **Bilateral Taubin** khóa cạnh `> 45°` + tách pháp tuyến cạnh sắc khi hiển thị 3D (`splitCreases: true`). Lúc đang quét (`step > 1`) vẫn giữ nguyên Surface Nets nhanh của `ed2648b`.
