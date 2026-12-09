<div align="center">
  <img src="../../assets/icon/icon.png" alt="ytm-rs Lossless logo" width="108">
  <h1>ytm-rs Lossless · Phiên bản Đa Nền Tảng</h1>
  <hr>
  <p><strong>Trình phát nhạc native cho YouTube Music &amp; Spotify hỗ trợ Bit-Perfect Audio, AutoMix &amp; Lossless FLAC.</strong></p>
  <p>Viết bằng Rust với <code>egui</code> và <code>rodio</code> — không dùng Electron, khớp sample-rate phần cứng trực tiếp, Queue Mix thông minh và kho Extension cài từ Git.</p>

  <p>
    <a href="https://github.com/vtungo7/ytm-rs-lossless/releases"><img src="https://img.shields.io/github/v/release/vtungo7/ytm-rs-lossless?include_prereleases&style=flat-square&color=2563eb&label=Ph%C3%A1t%20h%C3%A0nh" alt="Phát hành mới nhất"></a>
    <a href="https://github.com/grapedjuice/ytm-rs"><img src="https://img.shields.io/badge/Fork%20t%E1%BB%AB-grapedjuice%2Fytm--rs%20v0.4.1-ff4e45?style=flat-square" alt="Fork từ grapedjuice/ytm-rs"></a>
    <img src="https://img.shields.io/badge/Spotify-T%C3%ADch%20h%E1%BB%A3p%20Native-1db954?style=flat-square&logo=spotify&logoColor=white" alt="Spotify Native">
    <img src="https://img.shields.io/badge/%C3%82m%20thanh-Bit--Perfect%20%C2%B7%20AutoMix%20%C2%B7%20FLAC-7c3aed?style=flat-square" alt="Bit-Perfect, AutoMix, FLAC">
    <img src="https://img.shields.io/badge/N%E1%BB%81n%20t%E1%BA%A3ng-Windows%20x64-0078d4?style=flat-square" alt="Windows x64">
    <a href="../../LICENSE"><img src="https://img.shields.io/badge/Gi%E1%BA%A5y%20ph%C3%A9p-GPL--3.0-f59e0b?style=flat-square" alt="GPL-3.0"></a>
    <img src="https://img.shields.io/badge/Rust-2024%20Edition-dea584?style=flat-square&logo=rust&logoColor=white" alt="Rust">
  </p>

  <p>
    <a href="../../README.md">English</a> ·
    <strong>Tiếng Việt</strong>
  </p>

  <p>
    <a href="https://github.com/vtungo7/ytm-rs-lossless/releases"><img src="https://img.shields.io/badge/T%E1%BA%A2I_V%E1%BB%80-C%C3%A0i_%C4%91%E1%BA%B7t-2563eb?style=for-the-badge" alt="Tải về"></a>
    <a href="#tính-năng-nổi-bật"><img src="https://img.shields.io/badge/T%C3%8DNH_N%C4%82NG-Kh%C3%A1m_ph%C3%A1-16a34a?style=for-the-badge" alt="Tính năng"></a>
    <a href="#hình-ảnh-demo"><img src="https://img.shields.io/badge/DEMO-%E1%BA%A2nh_giao_di%E1%BB%87n-7c3aed?style=for-the-badge" alt="Ảnh demo"></a>
    <a href="#tự-biên-dịch-từ-mã-nguồn"><img src="https://img.shields.io/badge/BUILD-M%C3%A3_ngu%E1%BB%93n-ea580c?style=for-the-badge" alt="Build từ mã nguồn"></a>
    <a href="https://github.com/grapedjuice/ytm-rs"><img src="https://img.shields.io/badge/B%E1%BA%A2N_G%E1%BB%90C-ytm--rs-1f2937?style=for-the-badge&logo=github" alt="Bản gốc ytm-rs"></a>
  </p>
</div>

<p align="center">
  <img src="../screenshots/hero-demo.png" alt="Giao diện chính ytm-rs Lossless đang phát nhạc cùng lời bài hát và bộ chuyển đổi YouTube Music / Spotify" width="100%">
</p>

> [!IMPORTANT]
> **Thông tin bản Fork:** Đây là bản fork mở rộng thử nghiệm từ dự án gốc **[grapedjuice/ytm-rs](https://github.com/grapedjuice/ytm-rs)** (`v0.4.1`, giấy phép [`GPL-3.0-only`](../../LICENSE)).
> Phiên bản này kế thừa toàn bộ nền tảng Rust siêu nhẹ, kho 30 theme, lời bài hát karaoke, Listen Together và điều khiển hệ thống của bản gốc, đồng thời phát triển thêm hệ sinh thái **Spotify native**, **âm thanh Bit-Perfect + AutoMix**, **Queue Mix đa chế độ** và **Extension Repo Store hỗ trợ FLAC**.

---

## Mục lục

- [Điểm mới so với bản gốc](#điểm-mới-so-với-bản-gốc)
- [Tính năng nổi bật](#tính-năng-nổi-bật)
- [Hình ảnh Demo](#hình-ảnh-demo)
- [Cài đặt](#cài-đặt)
- [Tự biên dịch từ mã nguồn](#tự-biên-dịch-từ-mã-nguồn)
- [Bảo mật &amp; Quyền riêng tư](#bảo-mật--quyền-riêng-tư)
- [Giấy phép &amp; Ghi nhận](#giấy-phép--ghi-nhận)

---

## Điểm mới so với bản gốc

| Tính năng | Bản gốc `ytm-rs` 0.4.1 | Bản Fork này (`ytm-rs Lossless`) |
| --- | --- | --- |
| Giao diện & Audio Engine bằng Rust (`egui` + `rodio`) | Có | Có |
| YouTube Music Feed, Thư viện, Uploads & Radio | Có | Có |
| **Không gian đa nền tảng (`YouTube \| Spotify`)** | Chỉ hỗ trợ Transfer playlist | **Spotify Home, Thư viện, Tìm kiếm tách riêng, Thả tim & Tạo Playlist thật** |
| **Đề xuất bài tiếp theo bên Spotify** | Chưa có | Tự động nạp **Spotify Radio / Mix** vào hàng chờ khi chọn bài ở Search/Home |
| **Chế độ Mix trong Hàng chờ (Up Next)** | Smart Shuffle | **Similar · AI Mix · Artist · Album · Mood · Genre · Remix** |
| **Chế độ Bit-Perfect Audio** | Chưa có (luôn qua mixer/DSP) | **Bypass toàn bộ DSP + khớp sample-rate phần cứng** kèm hiển thị thông số trực tiếp |
| **Spotify-style AutoMix & Crossfade** | Chỉ có Crossfade tuyến tính | **AutoMix** (ước lượng BPM, cắt lặng `-46 dB`, equal-power sine/cosine & **DJ bass-swap 140 Hz**) + Crossfade 1–12s |
| **Tải & Phát Lossless FLAC đa nguồn** | `.m4a` / `.opus` | Định tuyến nguồn lossless đa luồng, tải file **`.flac` chuẩn container** & đổi luồng khi đang phát |
| **Kiểm tra thông số luồng (Song Info)** | Metadata cơ bản | Hiển thị **Codec, bit depth, kHz, routing mode, thanh tiến độ buffer & trạng thái Bit-Perfect/AutoMix** |
| **Kho Extension từ Git Repo** | Chép thư mục thủ công | Thêm extension trực tiếp từ link **GitHub / GitLab / Codeberg** & sắp xếp độ ưu tiên nguồn |

---

## Tính năng nổi bật

### 1. Trải nghiệm đa nền tảng: YouTube Music & Spotify tách biệt
- **Chuyển nhanh giữa 2 nền tảng (`YouTube | Spotify`):** Khi đứng ở tab YouTube Music, tìm kiếm và thao tác thuộc về YouTube Music; khi chuyển sang Spotify, Trang chủ, Thư viện, Tìm kiếm, nút Thả tim (Liked Songs) và Tạo Playlist đều đồng bộ trực tiếp với tài khoản Spotify của bạn (hỗ trợ hiển thị avatar tài khoản).
- **Cơ chế Next bài / Đề xuất chuẩn Spotify:** Chọn một bài hát đơn lẻ ở trang Tìm kiếm hoặc Trang chủ Spotify sẽ phát ngay bài đó và tự động nạp các bài tương tự vào **Tiếp theo (Up Next)** thay vì nhét các kết quả search còn lại vào hàng chờ; chọn phát Album/Playlist vẫn giữ danh sách kèm nối Autoplay khi hết list.

### 2. Chế độ Mix bài ngay trong Hàng chờ (Up Next)
Tùy biến hàng chờ chỉ bằng một cú bấm cho cả **Spotify** và **YouTube Music**:
- **Tương tự (Similar)** · **AI Mix** · **Theo nghệ sĩ (Artist)** · **Theo album (Album)**
- **Theo Tâm trạng (Mood):** `Chill`, `Energy`, `Focus`, `Late Night`, `Melancholic`, `Workout`, `Romance`, `Party`
- **Theo Thể loại (Genre):** `Pop`, `V-Pop`, `Ballad`, `Indie`, `R&B`, `Hip-Hop`, `EDM`, `Lo-Fi`, `Rock`, `Jazz`
- **Làm mới (Remix):** Tạo lại loạt đề xuất mới dựa trên mode đang chọn.

### 3. Âm thanh Audiophile: Bit-Perfect · AutoMix · Crossfade
- **Bit-Perfect (`Cài đặt › Âm thanh`):**
  - Bỏ qua hoàn toàn EQ, Reverb, Stereo Crossfeed/Balance, Limiter, chuẩn hóa âm lượng, volume phần mềm và fade khi tạm dừng.
  - Tự động dò cấu hình phần cứng hỗ trợ để khớp `(channels, sample_rate)` (44.1 kHz / 48 kHz / Hi-Res nếu DAC hỗ trợ) và tạo lại mixer khi đổi tần số lấy mẫu.
  - Hiển thị trạng thái thực tế (`Khớp tần số phần cứng` hoặc `Tần số dùng chung + Bypass DSP`) trong Cài đặt và **Thông tin bài hát**.
- **AutoMix phong cách Spotify (`Cài đặt › Phát nhạc`):**
  - Phân tích outro và ước lượng nhịp BPM bằng energy/onset flux, tự tính độ dài chuyển bài động, cắt khoảng lặng đầu bài (`-46 dB`), hòa trộn equal-power sine/cosine và **cắt dải trầm bass-swap tại 140 Hz** để hai bài hòa mượt như DJ mà không bị ù bass.
- **Crossfade tuyến tính (`1–12 giây`):** Tùy chỉnh linh hoạt khi hết bài hoặc khi bấm Next.

### 4. Lossless FLAC, Đổi luồng tức thì & Kiểm tra thông số
- **Thông tin bài hát (Song Info):** Xem rõ Codec (`FLAC`, `Opus`, `AAC`), bit depth, tần số kHz, chế độ định tuyến, host CDN, thời gian phân giải, tiến độ đệm buffer và trạng thái Bit-Perfect / AutoMix; cho phép đổi luồng phát ngay cả khi nhạc đang chạy.
- **Tải nhạc FLAC chuẩn:** Khi tải từ nguồn lossless, lưu ra đúng file `.flac` kèm ảnh bìa, metadata và lời bài hát LRC nhúng sẵn.

### 5. Kho Extension & Bảo mật dữ liệu
- **Cài Extension từ link Git:** Hỗ trợ thêm extension qua URL **GitHub / GitLab / Codeberg**, sắp xếp thứ tự ưu tiên nguồn và mở popup xác thực WebView2 tự động.
- **An toàn dữ liệu cá nhân:** Cookie Google & `sp_dc` Spotify được bảo vệ trong **Windows Credential Manager / System Keyring**; dữ liệu runtime nằm hoàn toàn tại máy người dùng và bị chặn tuyệt đối bởi `.gitignore`.

---

## Hình ảnh Demo

<table>
  <tr>
    <td align="center" width="50%">
      <img src="../screenshots/spotify-home.png" alt="Trang chủ Spotify, Tìm kiếm và Đề xuất Radio" width="100%"><br>
      <sub><b>Spotify Home, Tìm kiếm &amp; Đề xuất bài tiếp theo</b></sub>
    </td>
    <td align="center" width="50%">
      <img src="../screenshots/queue-mix-modes.png" alt="Các chế độ Mix trong Hàng chờ Up Next" width="100%"><br>
      <sub><b>Queue Mix Modes (AI Mix, Artist, Album, Mood, Genre)</b></sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="50%">
      <img src="../screenshots/audio-bitperfect-automix.png" alt="Cài đặt Bit-Perfect và AutoMix" width="100%"><br>
      <sub><b>Bit-Perfect Audio &amp; AutoMix / Crossfade</b></sub>
    </td>
    <td align="center" width="50%">
      <img src="../screenshots/song-info-stream.png" alt="Thông tin bài hát và đổi luồng phát" width="100%"><br>
      <sub><b>Song Info &amp; Đổi luồng khi đang phát</b></sub>
    </td>
  </tr>
  <tr>
    <td align="center" colspan="2">
      <img src="../screenshots/extension-store.png" alt="Kho Extension và ưu tiên nguồn Lossless" width="60%"><br>
      <sub><b>Kho Extension từ link Repo Git &amp; Độ ưu tiên nguồn</b></sub>
    </td>
  </tr>
</table>

---

## Cài đặt

Các bản cài đặt dựng sẵn được phát hành tại trang **[GitHub Releases](https://github.com/vtungo7/ytm-rs-lossless/releases)**:

- **Bộ cài Windows (`ytm-rs-exp-setup-0.4.3-win64.exe`):** Cài cho user hiện tại không cần quyền Admin, hỗ trợ Start Menu / Desktop shortcut, gỡ cài đặt sạch qua Windows Settings (`--silent`, `--uninstall`), dữ liệu lưu tại `%APPDATA%\ytm-rs\data`.
- **Bản Portable Windows (`ytm-rs-exp-portable-0.4.3-win64.zip`):** Giải nén ra bất kỳ đâu và chạy `ytm-rs.exe`; lưu toàn bộ cấu hình và cache ngay trong thư mục `data/` đi kèm (`portable.txt`).
- **Chế độ Web Local Player (`ytm-rs --web [port]`):** Mở giao diện trình phát nhạc trên trình duyệt tại `http://127.0.0.1:26541/` (thêm `--no-open` để không tự mở tab), dùng chung tài khoản, extension lossless, Queue Mix, Lyrics, EQ và thư mục tải về của client.
- **Linux Preview (`.deb` & Portable `.tar.gz`):** Build tự động trên GitHub Actions (`ubuntu-22.04`, `x86_64`) kèm sẵn gói extension. Yêu cầu thư viện hệ thống `libwebkit2gtk-4.1-0`, `libgtk-3-0`, `libasound2`, `libdbus-1-3` (khuyến nghị `libayatana-appindicator3-1` cho khay hệ thống).
- **macOS Preview (`.dmg` & `.app.zip` bản Apple Silicon `arm64` / Intel `x86_64`):** Build tự động trên macOS CI kèm sẵn extension và ký ad-hoc. Lần đầu mở nếu macOS Gatekeeper cảnh báo, bấm chuột phải → **Open** hoặc chạy `xattr -cr "/Applications/ytm-rs Lossless.app"`.

---

## Tự biên dịch từ mã nguồn

Yêu cầu **[Rust](https://rustup.rs)** (`x86_64-pc-windows-gnu`) và **[MSYS2](https://www.msys2.org/)** (UCRT64 tại `C:\msys64\ucrt64\bin`).

```powershell
$env:PATH = "C:\msys64\ucrt64\bin;$env:PATH"

cargo test --locked
cargo build --release
.\scripts\package-win.ps1
```

---

## Bảo mật & Quyền riêng tư

- Không thu thập telemetry hay analytics; không chứa sẵn mật khẩu, cookie hay token người dùng trong mã nguồn.
- Xem chi tiết tại [`SECURITY.md`](../../SECURITY.md) và [`PRIVACY.md`](../../PRIVACY.md).

---

## Giấy phép & Ghi nhận

- Phát hành theo giấy phép **[GNU General Public License v3.0 (`GPL-3.0-only`)](../../LICENSE)**.
- Phát triển dựa trên dự án gốc **[grapedjuice/ytm-rs](https://github.com/grapedjuice/ytm-rs)** và cộng đồng đóng góp (`egui`, `rodio`, `Symphonia`, `rquickjs`, `wry`, `Better Lyrics`).
- Đây là client không chính thức, không liên kết với YouTube, Google hay Spotify.
