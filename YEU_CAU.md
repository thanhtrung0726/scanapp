# Tổng hợp Yêu cầu & Lộ trình Cải thiện Scan3D

**Mốc chuẩn vàng (Golden Baseline)**: Commit `ed2648b` (tag `v3-dual-1mm`, GitHub Actions run `49871462759`).

---

## 1. Mục tiêu & Phần cứng
- **Thiết bị**: iPhone XS Max (camera trước **TrueDepth**), build qua **GitHub Actions** (`macos-15-intel` + `xcodegen`), cài qua **Sideloadly** trên Windows.
- **Đối tượng quét**: Vật thể 5–30 cm phục vụ thiết kế ngược (Geomagic Design X / CAD / in 3D).
- **Ưu tiên số 1**: Độ chính xác dưới 1 mm, bề mặt mesh **mượt mà như sáp (không chia ô/mảng)**, quét mượt không tụt FPS.

## 2. Quy trình quét & Giao diện đã chốt
1. **Tập trung chế độ `Model tĩnh`** (ẩn thanh chọn Bàn xoay ở màn hình chính).
2. **Giao diện 3 trạng thái**:
   - **Chờ quét**: Camera màu + điểm xanh lá xem trước, thanh **`Độ sâu` (200–800 mm)** và nút **`Quét`**.
   - **Đang quét**: **Chỉ hiển thị đám mây điểm 3D trực tiếp** đè lên camera (không chạy mesh lúc đang quét để 100% CPU dồn cho bám vật):
     - **Màu vàng cam**: vùng mới quét / còn thưa (`1–4` lần trúng) để biết chỗ nào cần quét thêm.
     - **Màu xanh lá ngọc**: vùng đã đủ dày và hội tụ (`>= 5` lần trúng).
   - **Quét xong (bấm `Dừng`)**: Dựng mesh mịn không chia ô (~2–4 giây) rồi tự chuyển thẳng sang **Model View 3D** (tâm xoay đặt ngay giữa vật thể), có menu **`Xuất file`** (`STL`, `OBJ`, `PLY nhị phân`, `PLY chữ`, `XYZ`, `ASC`), tự lưu `goc_*.ply`, và nút **`Xóa`** có xác nhận **Xóa / Không**.
3. **Phím cứng**: Bấm **Tăng / Giảm âm lượng** để **Quét / Dừng**.

## 3. Nhật ký bài học thực nghiệm
| Phiên bản | Trạng thái | Nguyên nhân kỹ thuật |
| :--- | :--- | :--- |
| **`ed2648b` (`v3-dual-1mm`)** | Mượt nhất & ổn định | Dùng `LensRectifier` + lọc bilateral `0.006` + `stride = 2`. |
| **`f86a4ca` / `d3edb5c`** | Lag / kém hơn | `stride = 1` quá tải hoặc bỏ `LensRectifier` làm lệch hình. |
| **`ff9d315` (`v3.1`)** | Nát & chia ô mảng | Ring buffer ghi đè làm phồng 800k điểm chồng lớp; lọc `0.0028` làm yếu ICP; `QEF` + `splitCreases` tạo vết cắt chia ô mảng. |

## 4. Kiến trúc bản mới (`v4`: Live Point Cloud + Offline Wendland-C2 IMLS)
1. **Gộp điểm theo pháp tuyến (`1.0 mm` Surfel Map)**: Các lượt quét đè lên nhau trong khoảng `1.4 mm` theo pháp tuyến được **gộp trung bình vào cùng 1 bề mặt** thay vì sinh lớp chồng lên 800k điểm rác.
2. **Bám vật chặt & không kẹt mốc 140k**:
   - Chỉ đưa vào `icpCloud` (`50.000` neo `2.5 mm`) những điểm đã hội tụ ổn định (`hits >= 3`), **không bao giờ ghi đè vòng lặp** bằng điểm trôi mới.
   - Nâng cấp lưới chiếu ICP từ `w/4 × h/4` lên **`w/3 × h/3`**, chạy **10 vòng lặp 3 pha** (`25 mm -> 12 mm -> 6 mm`) + trọng số Huber.
3. **Dựng mesh mịn ngoại tuyến bằng `Wendland-C2 IMLS` sau khi bấm Dừng** (`App/Mesher.swift`):
   - Tổng hợp trường ẩn mượt bậc C2 từ các surfel đã hội tụ (`0.9–1.3 mm`), tự lọc bỏ bụi điểm bay lơ lửng (`Union-Find`), chạy 2 vòng Taubin không teo hình và dùng **100% pháp tuyến hàn mượt** — không chia ô, không mảng gãy.
