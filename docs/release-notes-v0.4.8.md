## Spotube v0.4.8 (Windows / Android)

- Kiểm tra đúng bản thu trên Android và Windows. Ưu tiên ISRC khi cả hai catalog có mã, rồi kiểm tra tên, nghệ sĩ và thời lượng khi có dữ liệu. Nguồn thay thế cần khớp bài đã chọn.
- Kiểm tra FLAC trước khi chọn 320 kbps trên NetEase. App đọc header luồng để xác minh codec và giới hạn thời gian dùng cache của nguồn lossy dự phòng trên Android.
- Khi Qobuz trả lỗi giới hạn yêu cầu, app tạm ngừng gọi nguồn này rồi thử các nguồn đã bật khác. Chất lượng khả dụng phụ thuộc quyền phát và bản thu mà nhà cung cấp cấp cho phiên hiện tại.
- Android giữ khóa ký và dữ liệu khi cập nhật, thử lại một lần khi gặp lỗi mạng tạm thời, và cải thiện khả năng đổi thứ tự bài trong playlist Spotify.
- Bộ cài Windows có thể thay DLL khi updater của v0.4.7 vẫn đang nạp bản cũ, giúp hoàn tất cài đè.
