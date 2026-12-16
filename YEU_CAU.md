# Tổng hợp Yêu cầu & Mốc chuẩn vàng Scan3D

**Mốc chuẩn vàng số 1 (Champion Baseline)**: Commit **`efd34a0`** (`tag: v2-1.5mm`, GitHub Actions run **`49866180847`**) là bản tốt nhất và mịn nhất theo đánh giá thực tế. Mọi bản sửa đều **giữ nguyên 100% lõi lọc độ sâu, tính pháp tuyến, ICP và TSDF `1.5 mm` của `efd34a0`**.

---

## 1. Vì sao `efd34a0` vượt trội các bản khác
1. **Luồng depth trực tiếp + Pinhole thuần**: Không đồng bộ video qua CPU, không áp `LensRectifier` làm cong dữ liệu đã được Apple hiệu chỉnh thẳng.
2. **Cổng lọc mép nhiễu chặt (`0.005`, `0.34`, `x ± 2`)**: Loại bỏ sạch điểm nhiễu góc xéo và mép răng cưa trước khi vào ICP và TSDF.
3. **TSDF `192³` (`1.5 mm`) + Surface Nets hàn kín + Taubin 2 vòng (`0.40 / -0.42`)**: Khớp đúng sàn nhiễu thực của TrueDepth nên bề mặt sáp xanh vừa mịn đều vừa giữ chi tiết tốt, không bị rỗ hay chia ô mảng.

## 2. Những gì bổ sung trên đúng nền `efd34a0` (không đổi thuật toán lõi)
1. **Giao diện 3 trạng thái & Thao tác gọn**:
   - **Chờ quét**: Chỉ thanh **`Độ sâu` (200–800 mm)** + nút **`Quét`**.
   - **Đang quét**: Chỉ nút **`Dừng`** (vẫn xem live mesh sáp xanh mượt y như `efd34a0`).
   - **Quét xong**: Tự chuyển thẳng sang **Model View 3D** (đưa tâm vật về `(0, 0, 0)` để xoay 1 ngón cực dễ), có menu **`Xuất file`** (`STL`, `OBJ`, `PLY nhị phân`, `PLY chữ`, `XYZ`, `ASC`), tự lưu `goc_*.ply`, và nút **`Xóa`** có xác nhận **Xóa / Không**.
2. **Phím cứng Tăng / Giảm âm lượng**: Bấm nút âm lượng bất kỳ trên cạnh iPhone để **Quét / Dừng**.
3. **Mở trần `135k` điểm an toàn**: Tăng giới hạn neo `icpCloud` từ `15.000 -> 45.000` (cấp phát sẵn bộ nhớ `model` `262144` ô để không bị giật khi quét lớn, không ghi đè điểm trôi).
4. **Chống tự xoay mesh ở 0.9 vòng**: Chặn bước nhảy frame đơn vượt quá `0.16 rad (~9°)` hoặc `25 mm`, và tăng tốc `reset()` chỉ xóa vùng đã quét.
