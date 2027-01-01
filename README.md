# Thiết bị Đeo tay Theo dõi Sức khỏe Đa chế độ & Hệ thống Cảnh báo Từ xa (ĐATN — HCMUTE)

Đồ án Tốt nghiệp ngành Công nghệ Kỹ thuật Điện tử – Viễn thông, Khoa Điện – Điện tử, Trường Đại học Sư phạm Kỹ thuật TP. Hồ Chí Minh (HCMUTE).

- **Sinh viên thực hiện:** Lữ Chí Huy (MSSV: 21161005) & Nguyễn Quốc Hùng (MSSV: 21161455)
- **Giảng viên hướng dẫn:** ThS. Nguyễn Văn Phúc

## Cấu trúc kho lưu trữ

- `firmware_esp32_s3/`: Mã nguồn nhúng cho vi điều khiển **ESP32-S3-WROOM-1 (N16R8)** viết trên Arduino IDE + LVGL 8.3.11.
  - Thu thập và xử lý cảm biến sinh học & quán tính: **MAX30102** (Nhịp tim, SpO₂), **MLX90614ESF-BAA** (Thân nhiệt bề mặt), **MPU6050** (Đếm bước, phân loại 5 trạng thái vận động & máy trạng thái phát hiện té ngã 5 pha `FallFsmState`).
  - Giao diện màn hình tròn IPS 1,28 inch **GC9A01** (`240 × 240`), 4 nút nhấn hông (`MODE`, `SELECT`, `ENTER`, `SOS`), còi báo động thụ động PWM `2.731 Hz`.
  - Truyền thông song song **BLE 5.0 GATT Server** (tầm gần) và **Wi-Fi HTTPS/TLS** lên Firebase Realtime Database (tác vụ FreeRTOS trên Core 0) kèm đồng bộ giờ thực **SNTP** và bộ đệm ngoại tuyến.
- `app_flutter/`: Mã nguồn ứng dụng di động **Android** phát triển bằng **Flutter / Dart**.
  - Phân quyền hai vai trò độc lập: **Người đeo (User)** và **Người theo dõi (Guest)** với cơ chế mã phòng và phê duyệt quyền theo dõi.
  - Ưu tiên kết nối BLE (`flutter_blue_plus`) cho Người đeo, tự động chuyển tiếp dữ liệu và dự phòng qua **Firebase Realtime Database** (`http`).
  - Kênh thông báo báo động ưu tiên cao trên Android (`flutter_local_notifications`, `CATEGORY_ALARM`, `fullScreenIntent`) kèm khóa chống trùng lặp cảnh báo.

## Hướng dẫn nhanh

1. **Firmware ESP32-S3:** Mở `firmware_esp32_s3/esp32_s3_healthband_v83_face5.ino` bằng Arduino IDE (chọn board `ESP32S3 Dev Module`, Flash 16MB, OPI PSRAM, USB CDC On Boot), điền tên/mật khẩu Wi-Fi vào mảng `kKnownNetworks` rồi nạp qua cổng USB-C.
2. **Ứng dụng Android (Flutter):** Mở thư mục `app_flutter/`, chạy `flutter pub get` và `flutter run` (hoặc `flutter build apk`) trên thiết bị Android.
