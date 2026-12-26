# Kiểm tra chất lượng _gpt_Scan3D

Mở [checklist tương tác](./_gpt_Kiem_tra.html) trên trình duyệt để đánh dấu kết quả và xuất CSV. Mỗi lượt hãy đổi một thông số và giữ mesh gốc. Có thể dùng [mẫu nhật ký kích thước](./_gpt_Nhat_ky.csv) để so số đo.

## Vào tính năng mới

- Quét → mở tùy chọn → **Chất lượng & hiệu chuẩn**. Có công tắc Giữ mép, Độ phủ, Khép vòng và biểu mẫu hiệu chuẩn theo ba lần đo. Ở màn hình quét, nút Độ phủ / Bề mặt đổi lớp hiển thị. Nhấn **Chia sẻ báo cáo quét** sau Hoàn tất.
- Lớp màu so dữ liệu độ sâu đang thấy với voxel tích lũy tại vị trí đó. Đỏ khi trọng số dưới 12 hoặc bề mặt không khớp trong 1,5 voxel, vàng từ 12 đến dưới 48, xanh từ 48. Nơi không có độ sâu thì trong suốt. Tích lũy được nhiều lần ở một góc vẫn có thể xanh. Theo dõi thêm đường biên và quét mặt khuất từ các góc khác.
- Hệ số tỷ lệ bằng kích thước chuẩn chia trung vị ba số đo thô. Áp dụng lên độ sâu trước xử lý trong phiên mới. Cấu hình được lưu theo voxel và gương. Trạng thái bật/tắt áp dụng dùng chung. Chế độ CPU dự phòng chạy ở 1,5 mm. Không dùng chung kết quả so sánh giữa CPU và Metal.
- Khi trở về góc đầu sau một vòng, ICP đối chiếu với các điểm được giữ cố định từ đầu lượt. Chỉ khi hai lần khớp liên tiếp đủ nhất quán, ứng dụng mới hiệu chỉnh dần tư thế hiện tại. Nếu đã khóa khung marker, tư thế theo mốc được ưu tiên. Các khung hình cũ không được dựng lại. Nên giữ điểm đặc trưng gần giữa ảnh và chọn đường quét ngang tương đối đều.
- Trong Ghép, chọn lại cỡ voxel ở bước hòa lưới. 1 mm là mặc định. 0,8 mm là lựa chọn thử cho vật nhỏ. Xuất file giữ lưới đã dựng. TSDF khi hòa lưới khác với TSDF đo từ camera.

## Vì sao TSDF có phía trước và phía sau?

TSDF là trường khoảng cách có dấu, được giới hạn quanh bề mặt. Với một pixel đo độ sâu Z, ứng dụng tính d = Z − z của tâm voxel theo trục sâu camera. Nếu −sau ≤ d ≤ trước, phép đo có thể cập nhật voxel, tùy điều kiện lọc, vùng quét và trọng số. Giá trị chuẩn hóa của phép đo là d / trước, giới hạn trong khoảng −1 đến 1. Các lần quan sát được gộp theo trọng số. Lưới được dựng ở nơi giá trị đổi dấu.

| Chế độ Metal | Trước (gần camera) | Sau (xa camera) | Khoảng cập nhật với Z = 300 mm |
|---|---:|---:|---:|
| 0,8 mm | 3,8 mm | 2,0 mm | 296,2–302,0 mm |
| 1 mm | 4,5 mm | 2,4 mm | 295,5–302,4 mm |
| 1,35 mm | 6,0 mm | 3,2 mm | 294,0–303,2 mm |
| 1,8 mm | 7,5 mm | 4,0 mm | 292,5–304,0 mm |

Dải rộng hơn cho phép gộp nhiều phép đo dao động hơn, đồng thời tăng nguy cơ hòa lẫn hai mặt gần nhau. Dải hẹp quá dễ để lại vùng thiếu dữ liệu khi nhiễu hoặc trôi. Phần phía sau là khoảng cập nhật toán học, không phải độ sâu nhìn xuyên vật hay chiều dày miếng vá.

## Checklist

### 01 · Chuẩn bị

- [ ] 1. Ghi phiên bản IPA, iPhone, iOS, dung lượng trống, mức pin và nhiệt lúc bắt đầu.
- [ ] 2. Ký bản GPT bằng Bundle ID riêng. Mở ứng dụng, cấp camera, kiểm tra Local và bảo đảm bản Anti vẫn còn.
- [ ] 3. Lau camera. Giữ ánh sáng, tốc độ xoay, nền, ROI và vị trí vật cố định giữa hai lần so sánh.
- [ ] 4. Chọn vật nhám có góc bất đối xứng, cạnh thẳng và lỗ xuyên. Thêm một vật tròn trơn để thử tình huống dễ ghép nhầm.
- [ ] 5. Đo bằng thước kiểm tra được độ lặp. Ghi chiều dài, rộng, dày, đường kính hai miệng lỗ, khoảng cách tâm và bậc cao.
- [ ] 6. Chọn một chiều dài chuẩn từ 20 mm để hiệu chỉnh và ít nhất một kích thước khác để chấm kết quả. Ghi dung sai bạn thực sự cần.
- [ ] 7. Lưu bản quét thô trước khi cắt, vá, làm mịn, ép mesh hoặc chỉnh Scale thật. Mỗi lượt quét mới phải bắt đầu từ đầu.

### 02 · Mốc đối chứng

- [ ] 8. Bắt đầu ở Nhỏ 1 mm, tắt bù tỷ lệ, gương, giữ mép và khép vòng. Dùng cùng cấu hình vật và marker cho mọi phép so.
- [ ] 9. Chọn giới hạn xa hơn mặt sau của vật nhưng gần hơn nền nếu có thể. Kiểm tra cả gần 25 cm và 35 cm khi có độ sâu hợp lệ.
- [ ] 10. Đưa vật vào giữa, sau đó thử gần bốn góc ROI. Ghi hiện tượng xuyên nền, mất mép, cong mặt hoặc méo vuông.
- [ ] 11. Quét ít nhất ba lượt độc lập. Ghi cả lượt lỗi, không chỉ chọn bản đẹp nhất. Nếu còn bản cũ thì chạy cùng đường quét.
- [ ] 12. Kiểm tra nút Bắt đầu, Bắn tia, Tạm dừng, quét tiếp, Hoàn tất, Quét mới và phím âm lượng.

### 03 · Bản đồ độ phủ

- [ ] 13. Chạm nút Độ phủ / Bề mặt để đổi chế độ trong lúc quét. Kiểm tra hình không bị lật trái phải hoặc lệch khỏi vật.
- [ ] 14. Quét chậm một vùng mới. Vùng có số đo nhưng ít dữ liệu tích lũy phải chuyển dần từ đỏ, vàng sang xanh khi đủ hỗ trợ.
- [ ] 15. Bỏ qua một mặt, quay lại quét bù. So với hình mesh cuối, kiểm tra vùng báo thiếu có được cải thiện không.
- [ ] 16. Đưa một phần vật ra khỏi giới hạn đo. Vùng không có số đo phải trong suốt. Tách màu chấm marker khỏi màu phủ bề mặt.
- [ ] 17. Khi tạm dừng, thay đổi góc nhìn. Vùng mới không được tích lũy tới xanh chỉ vì đang xem. Kiểm tra lớp màu ẩn khi mất bám.
- [ ] 18. Kiểm tra quét với bản đồ tắt và bật trên cùng vật. So FPS, nhiệt, số lần mất bám và hình sau khi xuất.

### 04 · Giữ cạnh & lỗ

- [ ] 19. Chỉ thay công tắc Giữ mép. Quét cùng một pát với công tắc tắt rồi bật. Lặp lại theo thứ tự ngược khi máy đã nguội.
- [ ] 20. Dùng Mặt cắt qua cạnh vuông, gân mỏng và bậc. So độ bo góc, răng cưa, chiều dày và các mảnh rời.
- [ ] 21. Đo đường kính ở cả hai miệng lỗ và khoảng cách tâm. Kiểm tra mặt cắt dọc trục có màng giả hoặc lỗ bị thu hẹp không.
- [ ] 22. Thử lỗ mù, rãnh sâu và mép gần nền. Nếu không nhìn được đáy thì ghi chưa đo được, không dùng phần vá để tính độ sâu.
- [ ] 23. So mặt phẳng nhìn thẳng và nhìn nghiêng. Ghi vùng gợn sóng, nhiễu hoặc mất điểm do ánh sáng và vật liệu bóng, đen, trong.
- [ ] 24. Kiểm tra mặt sau bằng lượt quét riêng sau khi lật. Không dùng mốc cố định trên bàn để căn lại vật đã đổi tư thế so với bàn.

### 05 · Hiệu chuẩn tỷ lệ

- [ ] 25. Ở đúng cỡ voxel và cấu hình gương cần dùng, mở Chất lượng & hiệu chuẩn, tắt Áp dụng. Quét chuẩn ba lần độc lập ở cùng khoảng cách.
- [ ] 26. Trong CAD, fit hai mặt chuẩn song song rồi dùng Hình & Đo lấy khoảng cách, hoặc fit cùng một trụ để lấy đường kính. Không ép mesh hay scale.
- [ ] 27. Nhập số đo chuẩn và ba kết quả thô theo mm. Thử cả dấu phẩy và dấu chấm. Ví dụ chuẩn 100, đo 98,9 / 99 / 99,1 sẽ ra hệ số 1,010101.
- [ ] 28. Thử giá trị trống, âm, độ trải trên 1% hoặc tỷ lệ ngoài 0,95–1,05. Ứng dụng phải từ chối lưu hệ số mới.
- [ ] 29. Lưu và áp dụng. Xác nhận hệ số hiển thị, quét mới rồi kiểm tra hệ số trong báo cáo. File cũ phải giữ nguyên kích thước.
- [ ] 30. Quét lại ít nhất ba lần sau hiệu chỉnh. Đo kích thước ĐỘC LẬP, tốt nhất khác trục, chiều dài và vị trí. So sai lệch trước và sau.
- [ ] 31. Đổi cỡ voxel, bật gương với thiết bị gương phù hợp rồi đổi trở lại. Kiểm tra hệ số tách riêng, tồn tại khi mở lại app, tắt và xóa được.
- [ ] 32. Nếu kết quả chỉ tốt ở một khoảng cách hoặc sai lệch X, Y, Z trái dấu, tắt bù. Một hệ số không sửa được méo không đồng đều.

### 06 · Bám vật & khép vòng

- [ ] 33. Bắt đầu ở vùng có nhiều đặc điểm lệch tâm. Dùng cùng đường đi, so tắt và bật khép vòng, mỗi cấu hình ít nhất ba lượt.
- [ ] 34. Lia ngang chậm đủ 360° rồi giữ vài giây tại góc đầu. Ghi góc hiển thị, Khớp đầu hay chưa xác nhận, số lần mất bám và thời gian bắt lại.
- [ ] 35. Quét ngược chiều. Kiểm tra cả hai hướng đều theo dõi được. Không yêu cầu số góc trùng tuyệt đối với thước chia bàn xoay.
- [ ] 36. Thử 180° rồi quay ngược về 0°, và lăn điện thoại quanh trục nhìn. Không được báo khép vòng giả.
- [ ] 37. Kiểm tra trên hình trụ trơn, phẳng hoặc vật có hoa văn lặp. Từ chối khi thiếu đặc trưng tốt hơn tự nhảy sang vị trí sai.
- [ ] 38. Che một phần vật, ra khỏi khung rồi quay lại, tạm dừng và tiếp tục. Kiểm tra đúp mặt, nhảy vị trí và mất điểm tại chỗ nối.
- [ ] 39. So tiết diện đi qua điểm đầu và cuối vòng. Ghi độ rộng khe nối, mặt kép lớn nhất và độ lệch tâm ở khu vực xa đường nối.
- [ ] 40. Thử Model tĩnh và Bàn xoay, mỗi loại với và không marker. Khi dùng marker, thử khóa sớm rồi khóa khi đủ ít nhất ba mốc ổn định.
- [ ] 41. Với khung marker đã khóa, kiểm tra mốc vẫn cố định. Khớp đầu chỉ xác nhận hình học, mốc khóa được ưu tiên khi đặt tư thế.

### 07 · Độ phân giải và ghép

- [ ] 42. So quét Nhỏ 1 mm và 0,8 mm ở cùng khoảng cách, cùng giới hạn xa tối đa 400 mm. Giữ nguyên ánh sáng và chuyển động.
- [ ] 43. Ghi số tam giác, độ sắc cạnh, lỗ bị bít, sai số độc lập, khoảng hở, FPS, nhiệt và thời gian hoàn tất. Không dùng riêng số tam giác để kết luận.
- [ ] 44. Ghép cùng cặp A/B hai lần, ưu tiên cùng cặp điểm và kiểm tra tư thế giống nhau. Chỉ đổi voxel ghép 1 mm và 0,8 mm.
- [ ] 45. Thử cả ghép tự động và chấm tay ít nhất ba điểm không thẳng hàng. Kiểm tra màu sai lệch, tỷ lệ khớp và RMS trước khi hòa lưới.
- [ ] 46. Kiểm tra lựa chọn ghép 1,35 và 1,8 mm vẫn hoạt động trên vật lớn. Khi thiếu tài nguyên, xác nhận không lưu bản ghép bị cắt cụt.
- [ ] 47. Xuất STL, OBJ, PLY. Mở lại trên phần mềm khác với đơn vị mm, kiểm chiều dài chuẩn, hướng trục và mật độ mặt. File xuất giữ lưới đã dựng.
- [ ] 48. Chỉ giữ 0,8 mm trong quy trình nếu mức cải thiện lớn hơn dao động giữa các lượt và xứng đáng với thời gian, nhiệt cùng RAM tăng thêm.

### 08 · Ổn định & lưu dữ liệu

- [ ] 49. Quét liên tục 2–3 phút ở từng cấu hình. Ghi FPS đầu, giữa, cuối, cảnh báo nhiệt và phần trăm bộ nhớ khối. Dừng khi máy báo nóng hoặc gần đầy.
- [ ] 50. Quét liên tiếp năm lần, gồm một lần kết thúc khi chưa có dữ liệu. Kiểm tra không lẫn hình cũ, trạng thái khép vòng hoặc báo cáo cũ.
- [ ] 51. Thử chuyển ứng dụng rồi quay lại, khóa và mở màn hình. Kiểm tra camera, nút âm lượng, khả năng bám lại và dữ liệu Local.
- [ ] 52. Mở lại bản quét đã lưu, đo và so với bản xuất. Kiểm tra tệp CAD cũ, lưu bản sao sau chỉnh sửa và mở lại hình tham chiếu.
- [ ] 53. Thử cắt nền, xóa mảnh vụn, vá cả ba kiểu, làm mịn, hoàn tác và làm lại trên bản sao. Kiểm tra lỗ thật không bị vá ngoài ý muốn.
- [ ] 54. Kiểm tra mặt cắt, DXF, vòng chia và CSV nếu dùng CAD. So đường kính, khoảng cách tâm và kích thước xuất STEP với chuẩn độc lập.
- [ ] 55. Chia sẻ báo cáo ngay ở màn hình hoàn tất trước khi quét mới. Lưu kèm ảnh vùng lỗi, mesh thô và thông số cấu hình.

### 09 · Đánh giá

- [ ] 56. Tính sai lệch có dấu bằng số đo trừ chuẩn. Với mỗi kích thước ghi sai lệch trung bình, trung bình trị tuyệt đối, độ lệch chuẩn và trị tuyệt đối lớn nhất.
- [ ] 57. Ghi riêng số lượt hỏng trên tổng số lần thử, số lần mất bám mỗi phút, thời gian ghép, số lần phải chọn lại điểm và thời gian hoàn tất.
- [ ] 58. Nếu cần quyết định giữa hai cấu hình gần nhau, tăng lên ít nhất năm lượt mỗi cấu hình, đổi thứ tự ngẫu nhiên và kiểm tra thêm vật thứ hai.
- [ ] 59. Loại kết quả bị sai tỷ lệ, ghép nhầm, bít lỗ thật, mất dữ liệu hoặc vượt dung sai. Chưa có dung sai thì báo số đo và phạm vi dao động.
