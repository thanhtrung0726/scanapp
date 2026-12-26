# _gpt_Scan3D

Bản thử nghiệm iOS 16+ trên nhánh `_gpt_scan3d`. File `_gpt_Scan3D.ipa` chưa ký. Giữ Bundle ID riêng khi ký và cài để tránh đè bản khác. Ứng dụng dùng thư viện riêng. Nếu cần mở lại dữ liệu cũ, hãy giữ một bản sao cả thư mục ScanLibrary gồm index.json và các tệp .s3d.

## Thử bản ưu tiên chất lượng

- [Danh sách 59 phép kiểm tra và giải thích TSDF](./_gpt_Kiem_tra.md) · [Checklist HTML](./_gpt_Kiem_tra.html) · [Nhật ký đo CSV](./_gpt_Nhat_ky.csv). Tải HTML về máy rồi mở bằng trình duyệt để đổi độ sâu, đánh dấu kết quả và xuất báo cáo.
- Trong tùy chọn quét, chọn **Chất lượng & hiệu chuẩn** để bật/tắt lọc mép, độ phủ Metal, khép vòng và hiệu chỉnh tỷ lệ. Khởi đầu với 1 mm và hệ số 1. Khi hoàn tất, dùng **Chia sẻ báo cáo quét** trước khi quét mới.
- Với mẫu gợn sóng tổng hợp có bước 5 mm, biên độ 0,45 mm, [bài thử hòa lưới](./Tests/ScanChecks.swift) đo RMS theo Z của các đỉnh bên trong là 0,054 mm ở voxel 1 mm và 0,023 mm ở 0,8 mm. Mẫu không nhiễu, ghép hai lần ở tư thế trùng nhau. Kết quả chỉ kiểm tra thuật toán hòa lưới. Độ chính xác của từng iPhone phải đo với vật chuẩn.

## Quét và sửa lưới

1. **0,8 mm (Chi tiết)** dùng voxel 0,8 mm trên Metal, giới hạn xa nhất 400 mm. Thu hẹp khung vào vật. Nếu quá nóng, rớt khung hình hay báo gần đầy bộ nhớ khối, dừng và thử chế độ Nhỏ. Bước lưới không cho biết độ chính xác của cảm biến.
2. **Lỗ sâu** cần đo cả hai phía. Quét mặt A, lật vật, quét mặt B, giữ lại một phần mặt bên và một đặc điểm lệch tâm ở cả hai lượt. Vị trí mốc trên bàn so với vật đã thay đổi sau khi lật. Khi chưa thấy đáy lỗ mù, để trống số đo chiều sâu.
3. **Ghép** cho phép chọn ít nhất ba cặp điểm phân bố rộng, tránh thẳng hàng. Sau ICP, kiểm tra màu khoảng cách đến đỉnh gần nhất ở bản đích. Xanh lá ≤ 1 mm, vàng đến 2 mm, đỏ dưới 5 mm và xanh dương từ 5 mm hoặc ngoài vùng chung. Đây là phép so một chiều, có thể bị ảnh hưởng bởi mật độ lưới. Chỉ nhận kết quả có ít nhất 80 cặp, tỉ lệ khớp từ 10% và RMS tối đa 2 mm. Vật đối xứng vẫn có thể ghép sai.
4. **Vá lỗ** cho phép chỉnh ngưỡng chu vi rồi bấm Chọn tự động. Kiểm tra từng mép cam. Biên gần tròn được bỏ qua khi tự chọn. Chạm sát mép để đổi lựa chọn thủ công. Tránh vá lỗ bắt vít và vùng tiếp xúc cần giữ để dựng phôi. Xem trước rồi áp dụng hoặc bỏ. Tiếp tuyến và Độ cong dùng xấp xỉ theo pháp tuyến biên. Làm mịn cũng có xem trước.
5. **Lưu** khung CAD vào dự án S3D2. Tệp chỉ có lưới tiếp tục dùng S3D1. Trình đọc cũ có thể không đọc được S3D2. Khi cắt lưới có khung CAD, hãy lưu thành bản mới. Bản cắt chỉ giữ lưới.

## CAD trên điện thoại

- Vào **Chọn & Fit**, lưu một khung Phẳng và các Trụ. Trong **Hình & Đo → Công cụ → Mặt cắt / DXF / PCD**, chọn mặt chuẩn, chỉnh độ dịch rồi tạo mặt cắt. DXF dùng mm. Lớp SECTION_MM chứa các đoạn giao thực. REFERENCE chứa vòng tròn tham chiếu. PCD là đường tròn khớp qua các tâm đã chọn. Trục trụ được kéo dài tới mặt cắt nếu cần. Các đoạn giao có thể hở nếu mesh hở.
- Chọn các trụ cùng vòng chia, bỏ qua trục giữa. Ba tâm không thẳng hàng xác định một vòng tròn. Dùng thêm tâm để đánh giá sai lệch. CSV giữ tọa độ theo mặt chuẩn và sai lệch bán kính từng lỗ.
- **Phôi theo vết gãy** dùng mặt gốc trước khi làm mịn. Chọn Phẳng, khoanh một vùng tiếp xúc liên tục và bấm **Phôi** trước khi lưu khung. Chọn hướng, chiều cao và khe hở rồi dựng thử, xoay kiểm tra, xuất STL riêng. Mặt đáy theo dữ liệu quét, mặt trên phẳng. Khe hở tính theo hướng đùn. Chỉ dùng được với vùng một đường bao, không gấp ngược hoặc có lỗ. Hình dạng phần bị mất vẫn do người dùng thiết kế. Với khối phức tạp, có thể chuyển STL sang [ScanRuler](https://github.com/CNCKitchen/ScanRuler).

## Mặt bích STEP trên máy tính

Công cụ tùy chọn dùng [CadQuery](https://cadquery.readthedocs.io/en/latest/examples.html). Nó đùn đĩa, bo hai cạnh tròn ngoài và cắt các lỗ xuyên bằng phép trừ khối. Gốc XY ở tâm vòng chia. Tâm lỗ giữ sai lệch đã đo. Dùng Python 3.12 trên Windows trong thư mục repo và thay kích thước mẫu bằng số đo thực tế.

```powershell
py -3.12 -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r Tools\requirements.txt
.\.venv\Scripts\python.exe Tools\flange.py "$HOME\Downloads\_gpt_PCD.csv" --outer 80 --thickness 6 --bore 8 --fillet 0.5 --drill 5
```

Các tham số theo mm lần lượt là đường kính ngoài, chiều dày, đường kính lỗ tâm, bán kính bo và đường kính khoan chung. Bỏ `--drill` để giữ đường kính từng trụ. Tệp `_gpt_Flange_*.step` được tạo cạnh CSV. Đo kiểm trước khi gia công.

**MCP tùy chọn** dùng [Python SDK](https://github.com/modelcontextprotocol/python-sdk) qua stdio. Đặt chương trình là đường dẫn tuyệt đối đến Python trong môi trường trên. Đối số lần lượt là đường dẫn tuyệt đối tới `Tools/flange.py`, đường dẫn CSV và `--mcp`. Chỉ có hai công cụ. `pattern` đọc tọa độ và đường kính. `make_flange` nhận outer_mm, thickness_mm, bore_mm, fillet_mm, drill_mm và tạo STEP mới cạnh CSV. Chỉ kết nối với ứng dụng AI bạn tin cậy vì kết quả công cụ có thể được gửi tới nhà cung cấp AI. Ứng dụng iOS không tự khởi chạy MCP hay gửi bản quét.

## Kiểm thử

GitHub Actions chạy `Tests/geometry.py` trên macOS với các hàm Swift của ứng dụng và chuyển CSV mẫu sang `Tests/flange.py` để kiểm tra lại thể tích, đọc STEP và gọi MCP. Chỉ đăng bản thử khi build iOS và các bước kiểm thử thành công. Cần kiểm tra thêm trên iPhone có TrueDepth bằng vật mẫu đã đo, nhất là lỗ sâu, độ ổn định theo dõi, nhiệt độ và RAM.
