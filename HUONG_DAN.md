# RMA System — Web App chạy online (Supabase + GitHub Pages)

Bộ file:

| File | Dùng để |
|---|---|
| `supabase_setup.sql` | Dán vào Supabase › SQL Editor. Tạo 19 bảng, các hàm nghiệp vụ, phân quyền, kho ảnh, Realtime, dữ liệu mẫu và 4 tài khoản test |
| `config.js` | Chỗ duy nhất cần dán 2 mã Supabase |
| `index.html` | Cổng Khách hàng: trợ lý trả hàng (chatbot), gửi ảnh, tra cứu tiến độ, chính sách |
| `admin.html` | Cổng Nội bộ: CSKH, Kho/QC, Kế toán, Quản trị IT |

Không cần cài Node.js, không cần build. Chỉ cần 1 tài khoản Supabase và 1 tài khoản GitHub (đều miễn phí).

---

## Bước 1 · Tạo cơ sở dữ liệu trên Supabase

1. Vào **supabase.com** → **Start your project** → **Continue with GitHub** (hoặc đăng ký bằng email).
2. Bấm **New project**.
   - *Project name*: `rma-demo`
   - *Database Password*: bấm **Generate a password**, rồi lưu mật khẩu này lại (bản demo không dùng tới).
   - *Region*: **Southeast Asia (Singapore)**
   - Bấm **Create new project**. Đợi khoảng 1–2 phút đến khi trang dự án hiện ra.
3. Cột bên trái → bấm biểu tượng **SQL Editor** (hình `>_`).
4. Bấm **+ New query** (hoặc dùng tab trống đang mở).
5. Mở file `supabase_setup.sql` bằng Notepad → **Ctrl+A** → **Ctrl+C** → quay lại Supabase, bấm vào ô soạn thảo → **Ctrl+V**.
6. Bấm nút **Run** ở góc dưới bên phải (hoặc **Ctrl+Enter**).
   - Nếu hiện hộp cảnh báo *"Query has destructive operation"*, bấm **Run this query**. Cảnh báo này xuất hiện vì file có lệnh xóa bảng cũ để chạy lại được nhiều lần.
7. Kết quả đúng, ở khung *Results* phía dưới, là 1 dòng:
   `Đã cài xong RMA: 7 yêu cầu mẫu, 2 bản nháp, 4/4 tài khoản đăng nhập.`

> Nếu dòng kết quả ghi **0/4 tài khoản đăng nhập**, Supabase đã chặn việc tạo user bằng SQL. Hãy tạo tay 4 user:
> **Authentication** → **Users** → **Add user** → **Create new user**. Nhập email và mật khẩu `Rma@2026`, tick **Auto Confirm User**, rồi bấm **Create user**.
> Làm lần lượt cho `cskh@example.com`, `kho@example.com`, `ketoan@example.com`, `admin@example.com`. Vai trò được gán tự động theo email.

### Lấy 2 mã kết nối

- **Project URL**: bánh răng **Project Settings** (dưới cùng cột trái) → **Data API** → dòng **Project URL** → bấm **Copy**. Mã có dạng `https://abcdxyz.supabase.co`.
  Cách khác: bấm nút **Connect** ở thanh trên cùng của dự án.
- **Publishable key**: **Project Settings** → **API Keys** → dòng **Publishable key** (`sb_publishable_...`) → bấm **Copy**.
  Nếu dự án chỉ có tab **Legacy API keys**, copy dòng **anon · public** (`eyJ...`).

⚠️ **Không bao giờ** dán *secret key* hay *service_role key* vào web.

---

## Bước 4 · Dán mã và đưa web lên GitHub Pages

### 4.1 Dán 2 mã vào `config.js`
1. Chuột phải `config.js` → **Open with** → **Notepad**.
2. Thay `DÁN_PROJECT_URL_VÀO_ĐÂY` bằng Project URL. Giữ nguyên 2 dấu ngoặc kép.
3. Thay `DÁN_PUBLISHABLE_KEY_VÀO_ĐÂY` bằng Publishable key.
4. (Tùy chọn) Sửa `SHOP_NAME`, `HOTLINE`.
5. **Ctrl+S** để lưu.

### 4.2 Tạo repository và tải file lên
1. Vào **github.com** → đăng nhập → bấm dấu **+** góc trên bên phải → **New repository**.
2. *Repository name*: `rma-demo`. Chọn **Public** (GitHub Pages miễn phí cần Public). Bấm **Create repository**.
3. Ở trang repo vừa tạo, bấm link **uploading an existing file**.
4. Kéo thả 3 file `index.html`, `admin.html`, `config.js` vào khung và các file còn lại, gồm cả `supabase_setup.sql`.
5. Kéo xuống dưới → bấm **Commit changes**.

### 4.3 Bật GitHub Pages
1. Trong repo → tab **Settings** → cột trái mục *Code and automation* → **Pages**.
2. *Build and deployment* → *Source*: **Deploy from a branch**.
3. *Branch*: chọn **main**, thư mục **/(root)** → **Save**.
4. Đợi 1–2 phút rồi tải lại trang. Phía trên sẽ hiện **Your site is live at** `https://<tên-github>.github.io/rma-demo/`.

Link sử dụng:
- Khách hàng: `https://<tên-github>.github.io/rma-demo/`
- Nội bộ: `https://<tên-github>.github.io/rma-demo/admin.html`

Muốn sửa `config.js` sau này: mở file trong repo → biểu tượng ✏️ → sửa → **Commit changes**, đợi 1 phút rồi **Ctrl+F5**.

---

## Tài khoản test (mật khẩu chung `Rma@2026`)

| Email | Vai trò | Làm được gì |
|---|---|---|
| `cskh@example.com` | CSKH (Customer care) | Tiếp nhận bản nháp, tạo yêu cầu hủy/trả, ghi giao nhận (UC05), duyệt/từ chối/rút, vận đơn hoàn, kết luận ngoại lệ, đóng hồ sơ, nhập CSV, báo cáo |
| `kho@example.com` | Kho/QC (Warehouse staff) | Nhận hàng hoàn, ghi thực nhận, kiểm định, hướng xử lý, báo bất thường, chốt kiểm định |
| `ketoan@example.com` | Kế toán (Accountant) | Ghi thanh toán (UC06), xem hạn mức, lập và xác nhận phiếu hoàn |
| `admin@example.com` | Quản trị IT (Technical staff) | Tài khoản nhân viên, chính sách (R, ngưỡng rủi ro), báo cáo, lịch sử |

Chủ shop không đăng nhập (đúng Baseline v4). CSKH hoặc Quản trị bấm **Báo cáo → Xuất CSV gửi chủ shop**.

## Kịch bản demo 3 phút (2 máy để thấy Realtime)

1. **Máy A (điện thoại)** mở link Khách hàng → **Trả hàng / hoàn tiền** → *Hàng lỗi* → chụp 2 ảnh → mã đơn `a1004`, sản phẩm *Túi tote canvas*, SL 1 → **Gửi bản nháp** → nhận mã **DR-000x**.
2. **Máy B (laptop)** đăng nhập `cskh@example.com`. Thông báo *"Khách vừa gửi bản nháp"* hiện ngay, không cần tải lại.
3. CSKH mở bản nháp → tra đơn `a1004` → nhập SL 1 ở dòng *Túi tote* → **Tạo yêu cầu**. Hệ thống hiện cảnh báo rủi ro **Cao** cho khách C1001 (3 lần trả, 3 lý do). Đây chỉ là cảnh báo, CSKH vẫn tự quyết.
4. CSKH **Duyệt** → ghi vận đơn. Máy A ở tab **Tra cứu tiến độ** tự chuyển sang *Chờ nhận hàng hoàn* sau tối đa 5 giây.
5. Đăng nhập `kho@…` → ghi thực nhận, kết quả, hướng xử lý → nhập số chấp nhận → **Chốt kiểm định**.
6. Đăng nhập `ketoan@…` → thử hoàn 999.999 đ: bị chặn vì vượt hạn mức (FR-34). Hoàn 250.000 đ → nhập số chứng từ → **Xác nhận**.
7. CSKH **Đóng hồ sơ**. Máy A hiện *Hoàn tất · Số tiền đã hoàn 250.000 đ*.

Một số chỗ để demo bị chặn: duyệt **RQ-0002** (quá hạn 7 ngày), hủy đơn **77203** (đã bàn giao vận chuyển), hủy **77202** trước khi ghi "Còn trong kho".

> Ngày đặt và ngày nhận của đơn mẫu được tính lùi từ ngày chạy SQL. **Vào ngày demo, chạy lại `supabase_setup.sql`** để dữ liệu mẫu còn trong hạn 7 ngày. Lưu ý: chạy lại sẽ xóa sạch dữ liệu cũ.
> Dự án Supabase miễn phí có thể tự tạm dừng nếu lâu không dùng. Khi đó vào dashboard và bấm **Restore project**.

---

## Khớp tài liệu dự án

**Kiến trúc 3 lớp:** HTML (trình bày) → hàm RPC trong PostgreSQL (lớp nghiệp vụ, "RMA engine": mọi quy tắc nằm ở đây) → 19 bảng + Storage (dữ liệu).
Trình duyệt **không ghi thẳng vào bảng nào**. Mọi thao tác ghi đi qua hàm, và mỗi hàm là 1 giao dịch: trạng thái và lịch sử cùng thành công hoặc cùng hoàn tác (NFR-07).

| Data store | Bảng |
|---|---|
| D1 Staff accounts | `staff` (mật khẩu do Supabase Auth băm bcrypt) |
| D2 Orders and items | `customer`, `product`, `sales_order`, `order_item`, `delivery_fact`, `payment_fact` |
| D3 Requests and items | `rma_request`, `rma_item`, `return_shipment`, `evidence_photo` |
| D4 Inspection records | `inspection_report`, `inspection_line`, `inspection_exception` |
| D5 Refund records | `refund_voucher` |
| D6 Action history | `action_log` (trigger chặn sửa/xóa) |
| D7 Policy and settings | `return_policy` (có phiên bản) |
| D8 Risk assessments | `risk_assessment` |
| D9 Chatbot drafts | `chatbot_draft` |

| Tiến trình DFD | Hàm (RPC) | FR |
|---|---|---|
| P1 Receive & manage requests | `cskh_nhap_csv`, `rma_tra_cuu_don`, `cskh_tao_yeu_cau`, `rma_ds_yeu_cau`, `rma_chi_tiet`, `cskh_rut_yeu_cau` | 03–05, 08–16 |
| P2 Check eligibility | `_rma_remaining`, `_rma_checks`, `rma_kiem_tra` | 17–22 |
| P3 Review & decide | `cskh_duyet`, `cskh_tu_choi` | 23–25 |
| P4 Receive & inspect | `cskh_ghi_van_don`, `kho_ghi_nhan`, `kho_bao_bat_thuong`, `cskh_ket_luan`, `kho_chot` | 26–32 |
| P5 Refunds & close | `kt_ghi_thanh_toan`, `_rma_han_muc`, `kt_lap_phieu`, `kt_xac_nhan`, `kt_chua_thu`, `cskh_dong_ho_so` | 07, 33–37 |
| P6 Access & reports | `_rma_require` + RLS, `it_*`, `rma_thong_ke`, `rma_nhat_ky`, xuất CSV | 01, 02, 38–40 |
| P7 Assess risk | `_rma_risk`, `cskh_danh_gia_rui_ro` | 41 |
| P8 Guide customer | `kh_chinh_sach`, `kh_tao_ban_nhap`, `kh_tra_cuu` | 42 |

Trạng thái lưu đúng nhãn Baseline v4: 9 trạng thái hồ sơ, 2 trạng thái bản nháp, 2 trạng thái phiếu. Mã yêu cầu `RQ-nnnn` chỉ được cấp khi nhân viên tạo; mã bản nháp là `DR-nnnn`.

### Điểm khác hoặc bổ sung so với tài liệu (nên nêu trong báo cáo)
- **Công nghệ:** dùng Supabase (PostgreSQL trên cloud + Auth + Storage + Realtime) và HTML tĩnh, thay cho Flask/Jinja. Quy tắc nghiệp vụ vẫn chỉ nằm ở lớp giữa (hàm RPC). Không chạy offline (NFR-12).
- **Cổng Khách hàng** = chatbot hướng dẫn (FR-42) + **tra cứu tiến độ**. Phần tra cứu là mở rộng theo Đ-01/K-09: khách chỉ xem, không tự tạo yêu cầu RQ, không tự duyệt.
- Thêm 3 cột: `inspection_line.note` (FR-28 "ghi chú"), `action_log.order_id` và `action_log.detail`. Bỏ `staff.password_hash` vì Supabase Auth quản lý mật khẩu.
- Ảnh chỉ nhận JPG/PNG ≤ 5 MB (NFR-06), chưa nhận video. Ảnh lớn hơn 5 MB được tự thu nhỏ ở trình duyệt.
- Khách tra cứu tự cập nhật mỗi 5 giây (polling). Cổng nội bộ dùng Supabase Realtime. Nếu mất Realtime, trang tự làm mới mỗi 15 giây.

## Xử lý sự cố

| Hiện tượng | Cách xử lý |
|---|---|
| "Chưa kết nối Supabase" | `config.js` chưa dán mã hoặc thiếu dấu `"`. Sửa lại, đợi 1 phút, **Ctrl+F5** |
| "Máy chủ chưa được cài đặt" | Chưa chạy `supabase_setup.sql`, hoặc chạy lỗi giữa chừng. Chạy lại Bước 1 |
| "Sai email hoặc mật khẩu" | Xem lại kết quả 4/4 ở Bước 1, hoặc tạo user thủ công |
| "Tài khoản chưa được cấp vai trò" | Email đăng nhập chưa có trong bảng `staff`. Quản trị IT tạo ở trang **Nhân viên** |
| Góc trên báo "Mất Realtime" | Kiểm tra mạng. Trang vẫn tự làm mới mỗi 15 giây |
