# Dữ liệu

`don_hang_mau.csv` là dữ liệu đơn hàng mẫu của bản demo: 16 dòng hàng thuộc 11 đơn. Đây là **dữ liệu nhóm tự tạo** theo mẫu CSV nhập của hệ thống (FR-03), không phải bản trích từ dataset gốc. Cột `source` cho biết đơn mô phỏng kiểu dữ liệu nào:

- `DMC`: đơn dùng thử luồng trả hàng.
- `DataCo`: đơn dùng thử luồng hủy đơn.

`supabase_setup.sql` tạo sẵn các đơn này và tính ngày đặt lùi từ ngày chạy file. Ngày trong CSV vì vậy chỉ đúng với lần xuất 22/12/2026.

## Dataset gốc dùng khi phân tích

| Dataset | Nguồn |
|---|---|
| DataCo Smart Supply Chain | https://www.kaggle.com/shashwatwork/dataco-smart-supply-chain-for-big-data-analysis (DOI Mendeley: 10.17632/8gx2fvg2k6.5) |
| DMC 2016 (Data Mining Cup) | https://www.kaggle.com/datasets/oscarm524/predicting-returns-of-discounted-articles-sales |

Phần DMC 2016 nhóm dùng là 5.000 đơn đầu tiên (01–07/01/2014): 14.983 dòng hàng, 15.034 sản phẩm, 8.270 sản phẩm bị trả (55,0%), 3.256 đơn có trả hàng (65,1%). Mã khách trong dataset là mã ẩn danh. Repo chỉ dẫn link, không chép lại file, vì nhóm chưa xác minh được giấy phép phân phối của nguồn.
