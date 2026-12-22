# RMA System: quản lý hủy đơn, trả hàng và hoàn tiền

Web app của đồ án môn Phân tích và Thiết kế Hệ thống Thông tin (ISAD).

- Cổng Khách hàng: https://toof777.github.io/rma-demo/
- Cổng Nội bộ: https://toof777.github.io/rma-demo/admin.html
- Dữ liệu mẫu và nguồn dataset: [`dataset/`](dataset/)

| File | Nội dung |
|---|---|
| `index.html` | Cổng Khách hàng: trợ lý trả hàng, gửi ảnh, tra cứu tiến độ, chính sách |
| `admin.html` | Cổng Nội bộ: CSKH, Kho/QC, Kế toán, Quản trị IT |
| `supabase_setup.sql` | 19 bảng, hàm nghiệp vụ, phân quyền, dữ liệu mẫu, tài khoản test |
| `config.js` | Địa chỉ và khóa công khai của Supabase |
| `HUONG_DAN.md` | Hướng dẫn cài đặt, kịch bản demo, bảng khớp DFD → hàm → FR |

**Kiến trúc 3 lớp:** HTML + Tailwind (trình bày), hàm RPC trong PostgreSQL (nghiệp vụ), 19 bảng + Storage (dữ liệu). Trình duyệt không ghi thẳng vào bảng; mọi thao tác ghi đi qua hàm có kiểm tra vai trò.
