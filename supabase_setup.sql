-- =====================================================================================
--  RMA System — Cancel & Return Management  ·  Bản web chạy trên Supabase (PostgreSQL)
--  Khớp Baseline v4 (30/11/2026) và ERD 19 entity (schema_v5, 06/12/2026)
--
--  CÁCH DÙNG: dán TOÀN BỘ file này vào Supabase › SQL Editor › bấm Run (một lần).
--  Chạy lại lần nữa = xóa sạch dữ liệu RMA cũ và tạo lại dữ liệu mẫu từ đầu.
--
--  Kiến trúc 3 lớp:
--    Lớp trình bày  : index.html (Khách hàng) + admin.html (Nội bộ)
--    Lớp nghiệp vụ  : các hàm RPC trong file này ("RMA engine") — mọi quy tắc nằm ở đây
--    Lớp dữ liệu    : 19 bảng (D1–D9) + Storage lưu ảnh bằng chứng
--
--  Tài khoản test (mật khẩu chung: Rma@2026)
--    cskh@example.com    Customer care   (CSKH)
--    kho@example.com     Warehouse staff (Kho/QC)
--    ketoan@example.com  Accountant      (Kế toán)
--    admin@example.com   Technical staff (Quản trị IT)
-- =====================================================================================

create extension if not exists pgcrypto with schema extensions;

-- -------------------------------------------------------------------------------------
-- 0. DỌN DỮ LIỆU CŨ (để chạy lại nhiều lần không lỗi)
-- -------------------------------------------------------------------------------------
drop policy if exists rma_kh_upload    on storage.objects;
drop policy if exists rma_staff_upload on storage.objects;
drop policy if exists rma_staff_read   on storage.objects;

drop table if exists
  public.action_log, public.risk_assessment, public.refund_voucher, public.evidence_photo,
  public.inspection_exception, public.inspection_line, public.inspection_report,
  public.return_shipment, public.rma_item, public.rma_request, public.chatbot_draft,
  public.payment_fact, public.delivery_fact, public.order_item, public.sales_order,
  public.product, public.customer, public.return_policy, public.staff
cascade;
drop sequence if exists public.rq_seq, public.dr_seq;

do $$
declare f record;
begin
  for f in
    select p.oid::regprocedure as sig
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname ~ '^(_rma_|rma_|kh_|cskh_|kho_|kt_|it_)'
  loop
    execute format('drop function if exists %s cascade', f.sig);
  end loop;
end $$;

-- -------------------------------------------------------------------------------------
-- 1. BẢNG DỮ LIỆU — 19 entity, ánh xạ từ 9 data store của DFD
-- -------------------------------------------------------------------------------------

-- D1 Staff accounts · P6 · UC01, UC02, UC27
-- Mật khẩu do Supabase Auth băm bcrypt có salt (NFR-04) nên bảng này không lưu password_hash.
create table public.staff (
  staff_id   serial       primary key,
  username   varchar(120) not null unique check (username = lower(username) and username like '%_@_%'),
  full_name  varchar(80)  not null check (length(trim(full_name)) > 0),
  role       varchar(20)  not null check (role in ('Customer care','Warehouse staff','Accountant','Technical staff')),
  is_active  boolean      not null default true,
  created_at timestamptz  not null default now()
);

-- D7 Policy and settings · P6 (6.2) · UC27
create table public.return_policy (
  policy_version     serial      primary key,
  return_window_days smallint    not null default 7  check (return_window_days > 0),
  risk_window_days   smallint    not null default 30 check (risk_window_days > 0),
  high_min_returns   smallint    not null default 3  check (high_min_returns > 0),
  high_min_reasons   smallint    not null default 3  check (high_min_reasons > 0),
  medium_min_returns smallint    not null default 2  check (medium_min_returns > 0),
  is_active          boolean     not null default false,
  effective_from     timestamptz not null default now(),
  created_by         integer     not null references public.staff(staff_id),
  check (high_min_returns >= medium_min_returns)
);
create unique index ux_one_active_policy on public.return_policy (is_active) where is_active;

-- D2 Orders and items · P1 (1.1) · UC03, UC04
create table public.customer (
  customer_id varchar(20) primary key
);
create table public.product (
  product_id   varchar(20)  primary key,
  product_name varchar(120),
  category     varchar(60)
);
create table public.sales_order (
  order_id      varchar(20) primary key,
  customer_id   varchar(20) not null references public.customer(customer_id),
  order_date    date        not null,              -- dữ liệu demo đã dời sang 2026
  source        varchar(8)  not null check (source in ('DMC','DataCo')),
  source_status varchar(20),                       -- trạng thái gốc, chỉ tham khảo
  is_cancelled  boolean     not null default false -- "Cancelled" là cờ của đơn, không phải trạng thái hồ sơ
);
create index ix_order_customer on public.sales_order(customer_id);

create table public.order_item (
  order_id                varchar(20)   not null references public.sales_order(order_id),
  line_no                 smallint      not null check (line_no > 0),
  product_id              varchar(20)   not null references public.product(product_id),
  variant                 varchar(20),
  quantity                integer       not null check (quantity > 0),
  selling_price           numeric(12,2) not null check (selling_price >= 0),  -- đơn giá lúc mua (cố ý lưu)
  historical_returned_qty integer       not null default 0,
  primary key (order_id, line_no),
  check (historical_returned_qty between 0 and quantity)
);
create index ix_item_product on public.order_item(product_id);

-- D2 · dữ kiện đã xác minh · UC05 (CSKH), UC06 (Kế toán)
create table public.delivery_fact (
  order_id        varchar(20) primary key references public.sales_order(order_id),
  handover_status varchar(20) not null check (handover_status in ('Still in warehouse','Handed over')),
  received_date   date,
  verified_by     integer     not null references public.staff(staff_id),
  verified_at     timestamptz not null default now(),
  check (received_date is null or handover_status = 'Handed over')
);
create table public.payment_fact (
  order_id         varchar(20)   primary key references public.sales_order(order_id),
  collected_amount numeric(12,2) not null check (collected_amount >= 0),
  payment_method   varchar(10)   not null check (payment_method in ('COD','Card','E-wallet','Bank')),
  verified_by      integer       not null references public.staff(staff_id),
  verified_at      timestamptz   not null default now()
);

-- D9 Chatbot drafts · P8 · UC26
create table public.chatbot_draft (
  draft_id           char(7)     primary key check (draft_id ~ '^DR-[0-9]{4}$'),
  stated_order_code  varchar(30) not null check (length(trim(stated_order_code)) > 0),  -- khách tự gõ, KHÔNG phải FK
  stated_contact     varchar(80) not null check (length(trim(stated_contact)) > 0),
  reason_code        varchar(20) not null check (reason_code in ('Damaged','Wrong item','Not as described','Changed mind')),
  stated_details     text,
  checklist_complete boolean     not null default false,
  status             varchar(24) not null default 'Awaiting staff intake' check (status in ('Awaiting staff intake','Accepted')),
  created_at         timestamptz not null default now(),
  accepted_by        integer     references public.staff(staff_id),
  accepted_at        timestamptz,
  check ((status = 'Accepted') = (accepted_by is not null and accepted_at is not null))
);

-- D3 Requests and items · P1–P3 · UC07, UC08, UC10, UC13
create table public.rma_request (
  request_id     char(7)     primary key check (request_id ~ '^RQ-[0-9]{4}$'),
  request_type   varchar(12) not null check (request_type in ('Cancellation','Return')),
  order_id       varchar(20) not null references public.sales_order(order_id),
  reason_code    varchar(20) not null check (reason_code in ('Damaged','Wrong item','Not as described','Changed mind','Delivery too slow','Ordered twice')),
  reason_note    text,
  status         varchar(24) not null default 'Pending review' check (status in ('Pending review','Withdrawn','Rejected',
                   'Awaiting returned goods','Awaiting verification','Awaiting refund','Ready to close','Refunded','Completed')),
  draft_id       char(7)     unique references public.chatbot_draft(draft_id),
  policy_version integer     not null references public.return_policy(policy_version),
  created_by     integer     not null references public.staff(staff_id),
  created_at     timestamptz not null default now(),
  decided_by     integer     references public.staff(staff_id),
  decided_at     timestamptz,
  decision_note  text,
  closed_at      timestamptz,
  unique (request_id, order_id),
  check (status not in ('Rejected','Withdrawn') or decision_note is not null),
  check (status <> 'Completed' or closed_at is not null),
  check ((decided_by is null) = (decided_at is null))
);
create unique index ux_one_open_cancellation on public.rma_request (order_id)
  where request_type = 'Cancellation' and status not in ('Withdrawn','Rejected');
create index ix_request_order  on public.rma_request(order_id);
create index ix_request_status on public.rma_request(status);

create table public.rma_item (
  request_id    char(7)     not null,
  order_id      varchar(20) not null,
  line_no       smallint    not null,
  requested_qty integer     not null check (requested_qty > 0),
  primary key (request_id, order_id, line_no),
  foreign key (order_id, line_no)    references public.order_item (order_id, line_no),
  foreign key (request_id, order_id) references public.rma_request (request_id, order_id)
);

-- D3 · UC14 (CSKH ghi vận đơn hoàn)
create table public.return_shipment (
  request_id   char(7)     primary key references public.rma_request(request_id),
  carrier_name varchar(60) not null,
  waybill_no   varchar(40) not null,
  recorded_by  integer     not null references public.staff(staff_id),
  recorded_at  timestamptz not null default now(),
  unique (carrier_name, waybill_no)
);

-- D4 Inspection records · P4 · UC15–UC18
create table public.inspection_report (
  request_id   char(7)     primary key references public.rma_request(request_id),
  received_by  integer     not null references public.staff(staff_id),
  received_at  timestamptz not null default now(),
  finalized_by integer     references public.staff(staff_id),
  finalized_at timestamptz,
  check ((finalized_by is null) = (finalized_at is null))
);
create table public.inspection_line (
  request_id   char(7)     not null references public.inspection_report(request_id),
  order_id     varchar(20) not null,
  line_no      smallint    not null,
  received_qty integer     not null check (received_qty >= 0),
  result       varchar(16) not null check (result in ('Intact','Damaged','Wrong item','Missing parts')),
  disposition  varchar(24) not null check (disposition in ('Restock','Quarantine','Send back to customer')),
  accepted_qty integer     check (accepted_qty >= 0),
  note         text,                                   -- FR-28: "mỗi dòng một kết quả và ghi chú"
  inspected_by integer     not null references public.staff(staff_id),
  inspected_at timestamptz not null default now(),
  primary key (request_id, order_id, line_no),
  foreign key (request_id, order_id, line_no) references public.rma_item (request_id, order_id, line_no),
  check (accepted_qty is null or accepted_qty <= received_qty)
);
create table public.inspection_exception (
  exception_id   serial      primary key,
  request_id     char(7)     not null references public.inspection_report(request_id),
  order_id       varchar(20),
  line_no        smallint,
  exception_type varchar(17) not null check (exception_type in ('Empty parcel','Quantity mismatch','Wrong item','Damaged','Other')),
  description    text        not null,
  raised_by      integer     not null references public.staff(staff_id),
  raised_at      timestamptz not null default now(),
  conclusion     text,
  concluded_by   integer     references public.staff(staff_id),
  concluded_at   timestamptz,
  foreign key (request_id, order_id, line_no) references public.rma_item (request_id, order_id, line_no),
  check ((order_id is null) = (line_no is null)),
  check ((concluded_at is null) = (conclusion is null))
);

-- D3 / D4 / D9 · ảnh bằng chứng (K-11: file nằm trong Storage, CSDL lưu đường dẫn) · FR-15
create table public.evidence_photo (
  photo_id    serial       primary key,
  stage       varchar(13)  not null check (stage in ('Chatbot','Customer care','Inspection')),
  draft_id    char(7)      references public.chatbot_draft(draft_id),
  request_id  char(7)      references public.rma_request(request_id),
  file_path   varchar(255) not null unique,              -- tên file do hệ thống sinh (NFR-06)
  mime_type   varchar(10)  not null check (mime_type in ('image/jpeg','image/png')),
  size_kb     integer      not null check (size_kb between 1 and 5120),
  uploaded_by integer      references public.staff(staff_id),   -- NULL = khách qua chatbot
  uploaded_at timestamptz  not null default now(),
  check (num_nonnulls(draft_id, request_id) = 1),
  check ((stage = 'Chatbot') = (draft_id is not null))
);
create index ix_photo_request on public.evidence_photo(request_id);
create index ix_photo_draft   on public.evidence_photo(draft_id);

-- D5 Refund records · P5 · UC19–UC21
create table public.refund_voucher (
  voucher_id    serial        primary key,
  request_id    char(7)       not null unique references public.rma_request(request_id),  -- FR-35: tối đa 1 phiếu
  refund_amount numeric(12,2) not null check (refund_amount > 0),                         -- cố ý lưu
  basis_note    text          not null,
  status        varchar(24)   not null default 'Pending confirmation' check (status in ('Pending confirmation','Confirmed')),
  prepared_by   integer       not null references public.staff(staff_id),
  prepared_at   timestamptz   not null default now(),
  external_ref  varchar(40),
  confirmed_by  integer       references public.staff(staff_id),
  confirmed_at  timestamptz,
  check ((status = 'Confirmed') = (confirmed_at is not null and external_ref is not null and confirmed_by is not null))
);

-- D8 Risk assessments · P7 · UC25
create table public.risk_assessment (
  assessment_id     serial      primary key,
  request_id        char(7)     not null references public.rma_request(request_id),
  policy_version    integer     not null references public.return_policy(policy_version),
  returns_in_window smallint    not null check (returns_in_window >= 0),
  distinct_reasons  smallint    not null check (distinct_reasons >= 0),
  risk_level        varchar(16) not null check (risk_level in ('Low','Medium','High','Not enough data')),
  explanation       text        not null,
  assessed_at       timestamptz not null default now()
);

-- D6 Action history · mọi tiến trình ghi · UC22 (chỉ ghi thêm, không sửa/xóa)
create table public.action_log (
  log_id      bigserial   primary key,
  request_id  char(7)     references public.rma_request(request_id),
  draft_id    char(7)     references public.chatbot_draft(draft_id),
  order_id    varchar(20),
  action      varchar(80) not null,
  from_status varchar(24),
  to_status   varchar(24),
  actor_id    integer     references public.staff(staff_id),   -- NULL = khách / hệ thống
  detail      text,
  acted_at    timestamptz not null default now()
);
create index ix_log_request on public.action_log(request_id);
create index ix_log_time    on public.action_log(acted_at);

create sequence public.rq_seq;
create sequence public.dr_seq;

create function public._rma_log_immutable() returns trigger language plpgsql as $$
begin
  raise exception 'Lịch sử thao tác chỉ được ghi thêm, không được sửa hoặc xóa (FR-38).';
end $$;
create trigger trg_action_log_immutable before update or delete on public.action_log
  for each row execute function public._rma_log_immutable();

-- -------------------------------------------------------------------------------------
-- 2. HÀM NỘI BỘ (không gọi được từ trình duyệt)
-- -------------------------------------------------------------------------------------

create function public._rma_today() returns date language sql stable
as $$ select (now() at time zone 'Asia/Ho_Chi_Minh')::date $$;

create function public._rma_vnd(p numeric) returns text language sql immutable
as $$ select replace(to_char(p, 'FM999G999G999G990'), ',', '.') $$;

create function public._rma_norm(p text) returns text language sql immutable
as $$ select lower(regexp_replace(coalesce(p,''), '[\s\.\-\(\)\+]', '', 'g')) $$;

create function public._rma_role_vn(p text) returns text language sql immutable as $$
  select case p when 'Customer care' then 'CSKH' when 'Warehouse staff' then 'Kho/QC'
                when 'Accountant' then 'Kế toán' when 'Technical staff' then 'Quản trị IT' else coalesce(p,'?') end
$$;

-- P6 · 6.1 Xác thực quyền: nhân viên được nhận diện bằng email trong JWT của Supabase Auth
create function public._rma_me() returns public.staff
language sql stable security definer set search_path = public as $$
  select s.* from public.staff s
  where s.is_active and s.username = lower(coalesce(auth.jwt() ->> 'email', ''))
  limit 1
$$;

create function public.rma_my_role() returns text
language sql stable security definer set search_path = public as $$
  select s.role from public.staff s
  where s.is_active and s.username = lower(coalesce(auth.jwt() ->> 'email', ''))
  limit 1
$$;

create function public._rma_require(p_roles text[]) returns public.staff
language plpgsql stable security definer set search_path = public as $$
declare v public.staff;
begin
  v := public._rma_me();
  if v.staff_id is null then
    raise exception 'Phiên đăng nhập không hợp lệ hoặc tài khoản chưa được cấp quyền. Hãy đăng nhập lại bằng tài khoản nhân viên.';
  end if;
  if not (v.role = any(p_roles)) then
    raise exception 'Vai trò % không được phép làm thao tác này (NFR-05).', public._rma_role_vn(v.role);
  end if;
  return v;
end $$;

create function public._rma_log(p_request text, p_draft text, p_order text, p_action text,
                                 p_from text, p_to text, p_actor int, p_detail text)
returns void language sql security definer set search_path = public as $$
  insert into public.action_log(request_id, draft_id, order_id, action, from_status, to_status, actor_id, detail)
  values (p_request, p_draft, p_order, p_action, p_from, p_to, p_actor, p_detail);
$$;

create function public._rma_policy() returns public.return_policy
language sql stable security definer set search_path = public as $$
  select * from public.return_policy where is_active limit 1
$$;

-- P2 · 2.2 Xác thực số lượng · FR-18: còn được trả = đã mua − đã trả (lịch sử DMC + đã chấp nhận trong RMA) − đang giữ
create function public._rma_remaining(p_order text, p_line int, p_exclude text) returns int
language sql stable security definer set search_path = public as $$
  select oi.quantity - oi.historical_returned_qty
    - coalesce((select sum(il.accepted_qty)
                from public.inspection_line il
                join public.inspection_report ir on ir.request_id = il.request_id
                where il.order_id = oi.order_id and il.line_no = oi.line_no
                  and ir.finalized_at is not null and il.accepted_qty is not null
                  and il.request_id <> coalesce(p_exclude, '')), 0)
    - coalesce((select sum(ri.requested_qty)
                from public.rma_item ri
                join public.rma_request r on r.request_id = ri.request_id
                where ri.order_id = oi.order_id and ri.line_no = oi.line_no
                  and r.request_type = 'Return'
                  and r.status in ('Pending review','Awaiting returned goods','Awaiting verification')
                  and r.request_id <> coalesce(p_exclude, '')), 0)
  from public.order_item oi
  where oi.order_id = p_order and oi.line_no = p_line
$$;

-- P2 · 2.1–2.3 Kiểm tra điều kiện (dùng chung cho P1 tạo, P3 duyệt, P8 checklist)
-- Kết quả kiểm tra CHƯA phải quyết định duyệt. chan_tao = true nghĩa là lỗi này chặn ngay khi tạo.
create function public._rma_checks(p_loai text, p_order text, p_ly_do text, p_dong jsonb, p_exclude text, p_ngay date)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  o public.sales_order; df public.delivery_fact; pol public.return_policy;
  res jsonb := '[]'::jsonb; e jsonb; errs text[] := '{}'; ln int; rem int; nline int := 0; seen int[] := '{}';
  ngay date := coalesce(p_ngay, public._rma_today()); d int; ok boolean; msg text;
begin
  select * into o from public.sales_order where order_id = p_order;
  pol := public._rma_policy();
  if o.order_id is null then
    return jsonb_build_array(jsonb_build_object('fr','FR-17','ten','Đơn hàng tồn tại trong hệ thống','ok',false,
      'chi_tiet','Không tìm thấy mã đơn ' || coalesce(nullif(p_order,''),'(trống)') || '.','chan_tao',true));
  end if;
  select * into df from public.delivery_fact where order_id = p_order;

  if p_loai = 'Return' then
    res := res || jsonb_build_object('fr','FR-17','ten','Đủ thông tin bắt buộc: lý do và ít nhất 1 dòng hàng',
      'ok', (p_ly_do is not null and coalesce(jsonb_array_length(p_dong),0) > 0 and not o.is_cancelled),
      'chi_tiet', case when o.is_cancelled then 'Đơn đã bị hủy nên không thể trả hàng.'
                       when p_ly_do is null then 'Chưa chọn lý do trả hàng.'
                       when coalesce(jsonb_array_length(p_dong),0) = 0 then 'Chưa chọn dòng hàng nào.'
                       else 'Đủ thông tin.' end,
      'chan_tao', true);

    for e in select * from jsonb_array_elements(coalesce(p_dong, '[]'::jsonb)) loop
      nline := nline + 1;
      if coalesce(e->>'line_no','') !~ '^[0-9]{1,4}$' then
        errs := errs || format('Dòng thứ %s: số dòng không hợp lệ', nline); continue;
      end if;
      ln := (e->>'line_no')::int;
      if ln = any(seen) then errs := errs || format('Dòng %s bị chọn trùng', ln); continue; end if;
      seen := seen || ln;
      if not exists (select 1 from public.order_item where order_id = p_order and line_no = ln) then
        errs := errs || format('Dòng %s không thuộc đơn %s', ln, p_order); continue;
      end if;
      if coalesce(e->>'qty','') !~ '^[0-9]{1,6}$' or (e->>'qty')::int <= 0 then
        errs := errs || format('Dòng %s: số lượng phải là số nguyên dương (không nhận 0, số âm hay số lẻ)', ln); continue;
      end if;
      rem := public._rma_remaining(p_order, ln, p_exclude);
      if (e->>'qty')::int > rem then
        errs := errs || format('Dòng %s: yêu cầu %s nhưng chỉ còn được trả %s', ln, e->>'qty', rem);
      end if;
    end loop;
    res := res || jsonb_build_object('fr','FR-19','ten','Số lượng trả hợp lệ (FR-18 đã trừ số trả lịch sử và số đang giữ)',
      'ok', (cardinality(errs) = 0 and nline > 0),
      'chi_tiet', case when nline = 0 then 'Chưa có dòng hàng.' when cardinality(errs) = 0 then 'Mọi dòng đều hợp lệ.'
                       else array_to_string(errs, '; ') || '.' end,
      'chan_tao', true);

    if df.order_id is null then
      ok := false; msg := 'Chưa có dữ kiện giao nhận đã xác minh. CSKH cần ghi ngày khách nhận (UC05).';
    elsif df.handover_status <> 'Handed over' or df.received_date is null then
      ok := false; msg := 'Chưa xác minh ngày khách nhận hàng (UC05).';
    elsif ngay < df.received_date then
      ok := false; msg := format('Ngày yêu cầu %s sớm hơn ngày nhận %s.', to_char(ngay,'DD/MM/YYYY'), to_char(df.received_date,'DD/MM/YYYY'));
    else
      d := ngay - df.received_date;
      if d > pol.return_window_days then
        ok := false; msg := format('Quá hạn: ngày thứ %s kể từ khi nhận (%s), hạn trả R = %s ngày.', d, to_char(df.received_date,'DD/MM/YYYY'), pol.return_window_days);
      else
        ok := true;  msg := format('Ngày thứ %s/%s kể từ khi nhận (%s).', d, pol.return_window_days, to_char(df.received_date,'DD/MM/YYYY'));
      end if;
    end if;
    res := res || jsonb_build_object('fr','FR-21','ten', format('Đã xác minh khách nhận hàng và còn trong hạn %s ngày', pol.return_window_days),
      'ok', ok, 'chi_tiet', msg, 'chan_tao', false);

  elsif p_loai = 'Cancellation' then
    res := res || jsonb_build_object('fr','FR-17','ten','Đủ thông tin bắt buộc: lý do hủy',
      'ok', p_ly_do is not null, 'chi_tiet', case when p_ly_do is null then 'Chưa chọn lý do hủy.' else 'Đủ thông tin.' end, 'chan_tao', true);

    ok := not o.is_cancelled and not exists (
      select 1 from public.rma_request r where r.order_id = p_order and r.request_type = 'Cancellation'
        and r.status not in ('Withdrawn','Rejected') and r.request_id <> coalesce(p_exclude,''));
    res := res || jsonb_build_object('fr','FR-22','ten','Không trùng yêu cầu hủy (đơn chưa hủy, không có yêu cầu hủy khác đang mở)',
      'ok', ok, 'chi_tiet', case when o.is_cancelled then 'Đơn đã bị hủy trước đó.'
                                 when not ok then 'Đơn đang có một yêu cầu hủy khác chưa kết thúc.'
                                 else 'Không trùng.' end, 'chan_tao', true);

    if df.order_id is null then
      ok := false; msg := 'Chưa xác minh với kho. CSKH cần ghi trạng thái bàn giao (UC05) trước khi duyệt hủy.';
    elsif df.handover_status = 'Handed over' then
      ok := false; msg := 'Kho xác nhận đơn ĐÃ bàn giao cho vận chuyển, không hủy được.';
    else
      ok := true;  msg := 'Kho xác nhận đơn còn trong kho, chưa bàn giao.';
    end if;
    res := res || jsonb_build_object('fr','FR-20','ten','Chỉ hủy khi đã xác minh đơn chưa bàn giao vận chuyển',
      'ok', ok, 'chi_tiet', msg, 'chan_tao', false);
  else
    raise exception 'Loại yêu cầu phải là Hủy đơn (Cancellation) hoặc Trả hàng (Return).';
  end if;
  return res;
end $$;

create function public._rma_ok(p_checks jsonb, p_only_block boolean) returns boolean language sql immutable as $$
  select not exists (select 1 from jsonb_array_elements(p_checks) c
                     where (c->>'ok')::boolean = false and (not p_only_block or (c->>'chan_tao')::boolean))
$$;

create function public._rma_fail(p_checks jsonb, p_only_block boolean) returns text language sql immutable as $$
  select string_agg((c->>'fr') || ': ' || (c->>'chi_tiet'), ' | ')
  from jsonb_array_elements(p_checks) c
  where (c->>'ok')::boolean = false and (not p_only_block or (c->>'chan_tao')::boolean)
$$;

-- P5 · 5.2 · FR-34: hạn mức = min(giá trị hàng được chấp nhận; đã thu − đã hoàn − đang giữ cho phiếu khác)
-- Không hoàn phí vận chuyển. Thiếu dữ kiện thanh toán thì KHÔNG coi là 0.
create function public._rma_han_muc(p_request text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare r public.rma_request; pf public.payment_fact; v_gia numeric; v_hoan numeric; v_giu numeric; v_con numeric; v_ok boolean := true; v_ly_do text;
begin
  select * into r from public.rma_request where request_id = p_request;
  if r.request_type = 'Return' then
    select sum(il.accepted_qty * oi.selling_price) into v_gia
    from public.inspection_line il
    join public.inspection_report ir on ir.request_id = il.request_id and ir.finalized_at is not null
    join public.order_item oi on oi.order_id = il.order_id and oi.line_no = il.line_no
    where il.request_id = r.request_id;
  else
    select sum(oi.quantity * oi.selling_price) into v_gia from public.order_item oi where oi.order_id = r.order_id;
  end if;
  select * into pf from public.payment_fact where order_id = r.order_id;
  select coalesce(sum(v.refund_amount),0) into v_hoan from public.refund_voucher v join public.rma_request x on x.request_id = v.request_id
   where x.order_id = r.order_id and v.status = 'Confirmed' and v.request_id <> r.request_id;
  select coalesce(sum(v.refund_amount),0) into v_giu from public.refund_voucher v join public.rma_request x on x.request_id = v.request_id
   where x.order_id = r.order_id and v.status = 'Pending confirmation' and v.request_id <> r.request_id;

  if v_gia is null then
    v_ok := false; v_ly_do := 'Chưa chốt kiểm định nên chưa có giá trị hàng được chấp nhận.';
  elsif pf.order_id is null then
    v_ok := false; v_ly_do := 'Chưa có dữ kiện thanh toán đã xác minh (UC06). Hệ thống không coi số đã thu là 0.';
  end if;
  v_con := case when pf.order_id is null then null else pf.collected_amount - v_hoan - v_giu end;
  return jsonb_build_object(
    'gia_tri_chap_nhan', v_gia, 'da_thu', pf.collected_amount, 'phuong_thuc', pf.payment_method,
    'da_hoan', v_hoan, 'dang_giu', v_giu, 'con_duoc_hoan', v_con,
    'han_muc', case when v_ok then greatest(0, least(v_gia, v_con)) end,
    'ok', v_ok and greatest(0, least(v_gia, v_con)) > 0,
    'ly_do', coalesce(v_ly_do, case when greatest(0, least(v_gia, v_con)) <= 0 then 'Không còn tiền để hoàn cho đơn này.' end));
end $$;

-- P7 · 7.1–7.3 Đánh giá rủi ro trả hàng (FR-41) — chỉ cảnh báo, không tự quyết
create function public._rma_risk(p_request text) returns public.risk_assessment
language plpgsql security definer set search_path = public as $$
declare r public.rma_request; pol public.return_policy; v_cus text; v_hist int; v_n int; v_k int; v_reasons text; v_level text; v_expl text; a public.risk_assessment;
begin
  select * into r from public.rma_request where request_id = p_request;
  pol := public._rma_policy();
  select customer_id into v_cus from public.sales_order where order_id = r.order_id;
  select count(*) into v_hist from public.rma_request x join public.sales_order o on o.order_id = x.order_id
   where o.customer_id = v_cus and x.request_type = 'Return' and x.status <> 'Withdrawn' and x.request_id <> r.request_id;
  select count(*), count(distinct x.reason_code), string_agg(distinct x.reason_code, ', ')
    into v_n, v_k, v_reasons
    from public.rma_request x join public.sales_order o on o.order_id = x.order_id
   where o.customer_id = v_cus and x.request_type = 'Return' and x.status <> 'Withdrawn'
     and x.created_at >= r.created_at - make_interval(days => pol.risk_window_days) and x.created_at <= r.created_at;
  if v_hist = 0 then
    v_level := 'Not enough data';
    v_expl  := format('Khách %s chưa có yêu cầu trả hàng nào khác trong hệ thống.', v_cus);
  elsif v_n >= pol.high_min_returns and v_k >= pol.high_min_reasons then
    v_level := 'High';
    v_expl  := format('%s lần trả trong %s ngày với %s lý do khác nhau (%s). Ngưỡng High: ≥%s lần và ≥%s lý do.', v_n, pol.risk_window_days, v_k, v_reasons, pol.high_min_returns, pol.high_min_reasons);
  elsif v_n >= pol.medium_min_returns then
    v_level := 'Medium';
    v_expl  := format('%s lần trả trong %s ngày (%s). Ngưỡng Medium: ≥%s lần.', v_n, pol.risk_window_days, v_reasons, pol.medium_min_returns);
  else
    v_level := 'Low';
    v_expl  := format('%s lần trả trong %s ngày, dưới ngưỡng cảnh báo.', v_n, pol.risk_window_days);
  end if;
  insert into public.risk_assessment(request_id, policy_version, returns_in_window, distinct_reasons, risk_level, explanation)
  values (r.request_id, pol.policy_version, v_n, v_k, v_level, v_expl || ' Chỉ là cảnh báo, CSKH tự quyết định.')
  returning * into a;
  return a;
end $$;

-- Gắn ảnh đã tải lên Storage vào hồ sơ (kiểm tra file có thật, đúng loại, ≤ 5 MB — NFR-06)
create function public._rma_attach(p_paths jsonb, p_prefix text, p_stage text, p_draft text, p_request text, p_by int)
returns int language plpgsql security definer set search_path = public as $$
declare v_path text; v_meta jsonb; v_mime text; v_size bigint; n int := 0;
begin
  if p_paths is null or jsonb_typeof(p_paths) <> 'array' then return 0; end if;
  if jsonb_array_length(p_paths) > 6 then raise exception 'Mỗi lần chỉ gắn tối đa 6 ảnh.'; end if;
  for v_path in select jsonb_array_elements_text(p_paths) loop
    if v_path !~ ('^' || p_prefix || '/[0-9a-f-]{36}\.(jpg|png)$') then
      raise exception 'Đường dẫn ảnh không hợp lệ: %', v_path;
    end if;
    select o.metadata into v_meta from storage.objects o where o.bucket_id = 'rma-evidence' and o.name = v_path;
    if not found then raise exception 'Ảnh % chưa tải lên xong. Vui lòng thử lại.', v_path; end if;
    v_mime := coalesce(v_meta->>'mimetype', case when v_path like '%.png' then 'image/png' else 'image/jpeg' end);
    v_size := coalesce((v_meta->>'size')::bigint, 1024);
    if v_mime not in ('image/jpeg','image/png') then raise exception 'Chỉ nhận ảnh JPG hoặc PNG (NFR-06).'; end if;
    if v_size > 5 * 1024 * 1024 then raise exception 'Mỗi ảnh tối đa 5 MB (NFR-06).'; end if;
    insert into public.evidence_photo(stage, draft_id, request_id, file_path, mime_type, size_kb, uploaded_by)
    values (p_stage, p_draft, p_request, v_path, v_mime, greatest(1, ceil(v_size / 1024.0))::int, p_by);
    n := n + 1;
  end loop;
  return n;
end $$;

-- Tạo tài khoản đăng nhập Supabase Auth (dùng cho dữ liệu mẫu và màn hình Quản trị)
create function public._rma_tao_dang_nhap(p_email text, p_pass text) returns uuid
language plpgsql security definer set search_path = public, extensions as $$
declare v_id uuid; v_email text := lower(trim(p_email));
begin
  select id into v_id from auth.users where lower(email) = v_email limit 1;
  if v_id is not null then
    update auth.users set encrypted_password = extensions.crypt(p_pass, extensions.gen_salt('bf')),
           email_confirmed_at = coalesce(email_confirmed_at, now()), updated_at = now()
     where id = v_id;
    return v_id;
  end if;
  v_id := gen_random_uuid();
  insert into auth.users (instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
                          raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
                          confirmation_token, recovery_token, email_change_token_new, email_change,
                          email_change_token_current, phone_change, phone_change_token, reauthentication_token)
  values ('00000000-0000-0000-0000-000000000000', v_id, 'authenticated', 'authenticated', v_email,
          extensions.crypt(p_pass, extensions.gen_salt('bf')), now(),
          '{"provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb, now(), now(),
          '', '', '', '', '', '', '', '');
  insert into auth.identities (id, user_id, provider_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
  values (gen_random_uuid(), v_id, v_id::text,
          jsonb_build_object('sub', v_id::text, 'email', v_email, 'email_verified', true, 'phone_verified', false),
          'email', now(), now(), now());
  return v_id;
end $$;

-- -------------------------------------------------------------------------------------
-- 3. CỔNG KHÁCH HÀNG (vai trò anon) · P8 Guide customer returns · FR-42
--    Chatbot chỉ hướng dẫn và lưu bản nháp: không kiểm tra khách, không tra đơn,
--    không xét điều kiện, không duyệt, không hứa hoàn tiền.
-- -------------------------------------------------------------------------------------

-- 8.3 Lấy checklist điều kiện từ chính sách đang áp dụng (D7)
create function public.kh_chinh_sach() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('return_window_days', return_window_days, 'policy_version', policy_version)
  from public.return_policy where is_active
$$;

-- 8.1 Thu thông tin · 8.4 Lưu bản nháp & hiển thị kết quả
create function public.kh_tao_ban_nhap(p_ma_don text, p_lien_he text, p_ly_do text, p_san_pham text,
                                       p_so_luong int, p_mo_ta text default null, p_anh jsonb default '[]'::jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_id text; n int; v_need int; v_ok boolean;
begin
  p_ma_don := trim(coalesce(p_ma_don,'')); p_lien_he := trim(coalesce(p_lien_he,'')); p_san_pham := trim(coalesce(p_san_pham,''));
  if p_ma_don = '' then raise exception 'Thiếu mã đơn hàng: hãy nhập mã đơn in trên hóa đơn hoặc email xác nhận.'; end if;
  if length(p_ma_don) > 30 then raise exception 'Mã đơn hàng quá dài (tối đa 30 ký tự).'; end if;
  if p_lien_he = '' then raise exception 'Thiếu số điện thoại hoặc email để CSKH liên hệ lại.'; end if;
  if length(p_lien_he) > 80 then raise exception 'Thông tin liên hệ quá dài (tối đa 80 ký tự).'; end if;
  if p_ly_do is null or p_ly_do not in ('Damaged','Wrong item','Not as described','Changed mind') then
    raise exception 'Lý do trả hàng không hợp lệ: hãy chọn một lý do trong danh sách.';
  end if;
  if p_san_pham = '' then raise exception 'Thiếu tên sản phẩm muốn trả.'; end if;
  if length(p_san_pham) > 200 then raise exception 'Tên sản phẩm quá dài (tối đa 200 ký tự).'; end if;
  if p_so_luong is null or p_so_luong < 1 or p_so_luong > 99 then raise exception 'Số lượng muốn trả phải là số nguyên từ 1 đến 99.'; end if;
  if length(coalesce(p_mo_ta,'')) > 1000 then raise exception 'Mô tả quá dài (tối đa 1000 ký tự).'; end if;
  if (select count(*) from public.chatbot_draft
       where public._rma_norm(stated_contact) = public._rma_norm(p_lien_he) and created_at > now() - interval '1 hour') >= 5 then
    raise exception 'Bạn đã gửi 5 bản nháp trong 1 giờ qua. Vui lòng chờ hoặc liên hệ CSKH.';
  end if;

  v_id := 'DR-' || to_char(nextval('public.dr_seq'), 'FM0000');
  insert into public.chatbot_draft(draft_id, stated_order_code, stated_contact, reason_code, stated_details)
  values (v_id, p_ma_don, p_lien_he, p_ly_do,
          format('Sản phẩm: %s | Số lượng: %s', p_san_pham, p_so_luong) || coalesce(' | Mô tả: ' || nullif(trim(p_mo_ta),''), ''));
  n := public._rma_attach(p_anh, 'drafts', 'Chatbot', v_id, null, null);
  v_need := case p_ly_do when 'Damaged' then 2 when 'Wrong item' then 2 else 1 end;
  v_ok := n >= v_need;
  update public.chatbot_draft set checklist_complete = v_ok where draft_id = v_id;
  perform public._rma_log(null, v_id, null, 'Khách gửi bản nháp qua chatbot (FR-42)', null, 'Awaiting staff intake', null,
                          format('%s ảnh, checklist bằng chứng %s', n, case when v_ok then 'đủ' else 'chưa đủ' end));
  return jsonb_build_object('draft_id', v_id, 'status', 'Awaiting staff intake', 'checklist_complete', v_ok, 'so_anh', n, 'so_anh_can', v_need);
end $$;

-- Luồng 12 (RMA → KH): trạng thái bản nháp; mở rộng theo Đ-01: xem tiến độ yêu cầu đã được tiếp nhận
create function public.kh_tra_cuu(p_ma text, p_xac_minh text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare d public.chatbot_draft; r public.rma_request; v_ok boolean := false;
        v_code text := upper(trim(coalesce(p_ma,''))); v_x text := public._rma_norm(p_xac_minh);
begin
  if v_x <> '' and v_code ~ '^DR-[0-9]{4}$' then
    select * into d from public.chatbot_draft where draft_id = v_code;
    if d.draft_id is not null and public._rma_norm(d.stated_contact) = v_x then
      v_ok := true;
      select * into r from public.rma_request where draft_id = d.draft_id;
    end if;
  elsif v_x <> '' and v_code ~ '^RQ-[0-9]{4}$' then
    select * into r from public.rma_request where request_id = v_code;
    if r.request_id is not null then
      select * into d from public.chatbot_draft where draft_id = r.draft_id;
      if public._rma_norm(r.order_id) = v_x or (d.draft_id is not null and public._rma_norm(d.stated_contact) = v_x) then
        v_ok := true;
      end if;
    end if;
  end if;
  if not v_ok then
    raise exception 'Không tìm thấy hồ sơ khớp. Kiểm tra lại mã (DR-xxxx hoặc RQ-xxxx) và số điện thoại/email đã khai (hoặc mã đơn hàng).';
  end if;

  return jsonb_build_object(
    'ban_nhap', case when d.draft_id is null then null else jsonb_build_object(
        'draft_id', d.draft_id, 'status', d.status, 'created_at', d.created_at, 'reason_code', d.reason_code,
        'stated_order_code', d.stated_order_code, 'stated_details', d.stated_details, 'checklist_complete', d.checklist_complete,
        'so_anh', (select count(*) from public.evidence_photo p where p.draft_id = d.draft_id)) end,
    'yeu_cau', case when r.request_id is null then null else jsonb_build_object(
        'request_id', r.request_id, 'request_type', r.request_type, 'status', r.status, 'order_id', r.order_id,
        'reason_code', r.reason_code, 'created_at', r.created_at, 'decided_at', r.decided_at, 'closed_at', r.closed_at,
        'ly_do_ket_thuc', case when r.status in ('Rejected','Withdrawn') then r.decision_note end,
        'dong', (select coalesce(jsonb_agg(jsonb_build_object('san_pham', coalesce(p.product_name, p.product_id), 'variant', oi.variant,
                         'so_luong', ri.requested_qty, 'chap_nhan', il.accepted_qty) order by ri.line_no), '[]'::jsonb)
                 from public.rma_item ri
                 join public.order_item oi on oi.order_id = ri.order_id and oi.line_no = ri.line_no
                 join public.product p on p.product_id = oi.product_id
                 left join public.inspection_line il on il.request_id = ri.request_id and il.order_id = ri.order_id and il.line_no = ri.line_no
                 where ri.request_id = r.request_id),
        'van_don', (select jsonb_build_object('hang', s.carrier_name, 'ma', s.waybill_no) from public.return_shipment s where s.request_id = r.request_id),
        'hoan_tien', (select jsonb_build_object('status', v.status,
                              'so_tien', case when v.status = 'Confirmed' then v.refund_amount end, 'confirmed_at', v.confirmed_at)
                      from public.refund_voucher v where v.request_id = r.request_id)) end,
    'dong_thoi_gian', (select coalesce(jsonb_agg(jsonb_build_object('thoi_diem', l.acted_at, 'trang_thai', l.to_status) order by l.log_id), '[]'::jsonb)
                       from public.action_log l
                       where l.to_status is not null
                         and ((d.draft_id is not null and l.draft_id = d.draft_id and l.request_id is null)
                           or (r.request_id is not null and l.request_id = r.request_id)))
  );
end $$;

-- -------------------------------------------------------------------------------------
-- 4. CỔNG NỘI BỘ — dùng chung (đăng nhập bằng Supabase Auth, phân quyền ở phía xử lý)
-- -------------------------------------------------------------------------------------

-- P6 · 6.1 (FR-01): trả về hồ sơ nhân viên của phiên hiện tại
create function public.rma_toi() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('staff_id', s.staff_id, 'username', s.username, 'full_name', s.full_name, 'role', s.role)
  from public._rma_me() s where s.staff_id is not null
$$;

-- P1 · 1.3 · FR-12, FR-13 (lọc loại, trạng thái, ngày tạo; tìm theo mã)
create function public.rma_ds_yeu_cau(p_loai text default null, p_trang_thai text default null,
                                      p_tu date default null, p_den date default null, p_tim text default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare me public.staff; v_st text[]; res jsonb;
begin
  me := public._rma_require(array['Customer care','Warehouse staff','Accountant','Technical staff']);
  v_st := case when nullif(trim(coalesce(p_trang_thai,'')),'') is null then null else string_to_array(p_trang_thai, ',') end;
  select coalesce(jsonb_agg(to_jsonb(x) order by x.created_at desc, x.request_id desc), '[]'::jsonb) into res from (
    select r.request_id, r.request_type, r.order_id, o.customer_id, r.reason_code, r.status, r.created_at,
           r.decided_at, r.closed_at, r.draft_id, s.full_name as created_by_name,
           (select coalesce(sum(i.requested_qty),0) from public.rma_item i where i.request_id = r.request_id) as tong_sl,
           v.status as phieu_hoan,
           case when me.role = 'Warehouse staff' then null else v.refund_amount end as so_tien_hoan,
           case when ir.request_id is null then null when ir.finalized_at is not null then 'Đã chốt' else 'Đang kiểm' end as kiem_dinh,
           (select count(*) from public.inspection_exception e where e.request_id = r.request_id and e.concluded_at is null) as ngoai_le_mo,
           sh.waybill_no
    from public.rma_request r
    join public.sales_order o on o.order_id = r.order_id
    join public.staff s on s.staff_id = r.created_by
    left join public.refund_voucher v on v.request_id = r.request_id
    left join public.inspection_report ir on ir.request_id = r.request_id
    left join public.return_shipment sh on sh.request_id = r.request_id
    where (nullif(p_loai,'') is null or r.request_type = p_loai)
      and (v_st is null or r.status = any(v_st))
      and (p_tu  is null or (r.created_at at time zone 'Asia/Ho_Chi_Minh')::date >= p_tu)
      and (p_den is null or (r.created_at at time zone 'Asia/Ho_Chi_Minh')::date <= p_den)
      and (nullif(trim(coalesce(p_tim,'')),'') is null
           or r.request_id ilike '%' || trim(p_tim) || '%' or r.order_id ilike '%' || trim(p_tim) || '%'
           or o.customer_id ilike '%' || trim(p_tim) || '%')
    order by r.created_at desc, r.request_id desc
    limit 1000
  ) x;
  return res;
end $$;

-- P3 · 3.1 Nạp hồ sơ · FR-14, FR-15, FR-38 (chi tiết + dòng hàng + ảnh + lịch sử)
create function public.rma_chi_tiet(p_request_id text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare me public.staff; r public.rma_request; v_money boolean; v_risk boolean; v_dong jsonb;
begin
  me := public._rma_require(array['Customer care','Warehouse staff','Accountant','Technical staff']);
  select * into r from public.rma_request where request_id = upper(trim(p_request_id));
  if r.request_id is null then raise exception 'Không tìm thấy yêu cầu %.', p_request_id; end if;
  v_money := me.role in ('Customer care','Accountant','Technical staff');
  v_risk  := me.role in ('Customer care','Technical staff');
  select coalesce(jsonb_agg(jsonb_build_object('line_no', i.line_no, 'qty', i.requested_qty)), '[]'::jsonb)
    into v_dong from public.rma_item i where i.request_id = r.request_id;

  return jsonb_build_object(
    'vai_tro', me.role,
    'yeu_cau', to_jsonb(r) || jsonb_build_object(
        'created_by_name', (select full_name from public.staff where staff_id = r.created_by),
        'decided_by_name', (select full_name from public.staff where staff_id = r.decided_by)),
    'don', (select to_jsonb(o) from public.sales_order o where o.order_id = r.order_id),
    'dong', (select coalesce(jsonb_agg(jsonb_build_object(
                'line_no', ri.line_no, 'product_id', oi.product_id, 'product_name', p.product_name, 'variant', oi.variant,
                'quantity', oi.quantity, 'selling_price', oi.selling_price, 'historical_returned_qty', oi.historical_returned_qty,
                'requested_qty', ri.requested_qty,
                'con_duoc_tra', public._rma_remaining(ri.order_id, ri.line_no, r.request_id),
                'received_qty', il.received_qty, 'result', il.result, 'disposition', il.disposition,
                'accepted_qty', il.accepted_qty, 'note', il.note,
                'inspected_by_name', (select full_name from public.staff where staff_id = il.inspected_by)) order by ri.line_no), '[]'::jsonb)
             from public.rma_item ri
             join public.order_item oi on oi.order_id = ri.order_id and oi.line_no = ri.line_no
             join public.product p on p.product_id = oi.product_id
             left join public.inspection_line il on il.request_id = ri.request_id and il.order_id = ri.order_id and il.line_no = ri.line_no
             where ri.request_id = r.request_id),
    'dong_don', (select coalesce(jsonb_agg(jsonb_build_object('line_no', oi.line_no, 'product_id', oi.product_id,
                    'product_name', p.product_name, 'variant', oi.variant, 'quantity', oi.quantity, 'selling_price', oi.selling_price) order by oi.line_no), '[]'::jsonb)
                 from public.order_item oi join public.product p on p.product_id = oi.product_id where oi.order_id = r.order_id),
    'giao_nhan', (select to_jsonb(df) || jsonb_build_object('verified_by_name', s.full_name)
                  from public.delivery_fact df join public.staff s on s.staff_id = df.verified_by where df.order_id = r.order_id),
    'thanh_toan', case when v_money then (select to_jsonb(pf) || jsonb_build_object('verified_by_name', s.full_name)
                  from public.payment_fact pf join public.staff s on s.staff_id = pf.verified_by where pf.order_id = r.order_id) end,
    'van_don', (select to_jsonb(x) || jsonb_build_object('recorded_by_name', s.full_name)
                from public.return_shipment x join public.staff s on s.staff_id = x.recorded_by where x.request_id = r.request_id),
    'kiem_dinh', (select to_jsonb(ir) || jsonb_build_object(
                    'received_by_name', (select full_name from public.staff where staff_id = ir.received_by),
                    'finalized_by_name', (select full_name from public.staff where staff_id = ir.finalized_by))
                  from public.inspection_report ir where ir.request_id = r.request_id),
    'ngoai_le', (select coalesce(jsonb_agg(to_jsonb(e) || jsonb_build_object(
                    'raised_by_name', (select full_name from public.staff where staff_id = e.raised_by),
                    'concluded_by_name', (select full_name from public.staff where staff_id = e.concluded_by)) order by e.exception_id), '[]'::jsonb)
                 from public.inspection_exception e where e.request_id = r.request_id),
    'phieu_hoan', case when v_money then (select to_jsonb(v) || jsonb_build_object(
                    'prepared_by_name', (select full_name from public.staff where staff_id = v.prepared_by),
                    'confirmed_by_name', (select full_name from public.staff where staff_id = v.confirmed_by))
                  from public.refund_voucher v where v.request_id = r.request_id) end,
    'han_muc', case when v_money and r.status in ('Awaiting refund','Refunded','Completed','Ready to close') then public._rma_han_muc(r.request_id) end,
    'rui_ro', case when v_risk then (select to_jsonb(a) from public.risk_assessment a where a.request_id = r.request_id order by a.assessment_id desc limit 1) end,
    'ban_nhap', (select to_jsonb(d) from public.chatbot_draft d where d.draft_id = r.draft_id),
    'anh', (select coalesce(jsonb_agg(jsonb_build_object('photo_id', p.photo_id, 'stage', p.stage, 'file_path', p.file_path,
                    'size_kb', p.size_kb, 'uploaded_at', p.uploaded_at, 'by', coalesce(s.full_name, 'Khách hàng')) order by p.photo_id), '[]'::jsonb)
            from public.evidence_photo p left join public.staff s on s.staff_id = p.uploaded_by
            where p.request_id = r.request_id or (r.draft_id is not null and p.draft_id = r.draft_id)),
    'kiem_tra', case when r.status = 'Pending review' then public._rma_checks(r.request_type, r.order_id, r.reason_code, v_dong, r.request_id,
                                   (r.created_at at time zone 'Asia/Ho_Chi_Minh')::date) end,
    'lich_su', (select coalesce(jsonb_agg(jsonb_build_object('acted_at', l.acted_at, 'action', l.action, 'from_status', l.from_status,
                    'to_status', l.to_status, 'actor', coalesce(s.full_name, 'Khách hàng / hệ thống'), 'detail', l.detail) order by l.log_id), '[]'::jsonb)
                from public.action_log l left join public.staff s on s.staff_id = l.actor_id
                where l.request_id = r.request_id or (r.draft_id is not null and l.draft_id = r.draft_id))
  );
end $$;

-- P1 · 1.1 · FR-04, FR-05: tra cứu đơn theo mã, xem chi tiết và các dòng hàng
create function public.rma_tra_cuu_don(p_order_id text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare me public.staff; o public.sales_order;
begin
  me := public._rma_require(array['Customer care','Accountant','Technical staff']);
  select * into o from public.sales_order where order_id = trim(coalesce(p_order_id,''));
  if o.order_id is null then raise exception 'Không tìm thấy đơn hàng "%". Kiểm tra lại mã đơn (phân biệt chữ hoa/thường).', p_order_id; end if;
  return jsonb_build_object(
    'vai_tro', me.role,
    'don', to_jsonb(o),
    'dong', (select coalesce(jsonb_agg(jsonb_build_object('line_no', oi.line_no, 'product_id', oi.product_id, 'product_name', p.product_name,
                 'category', p.category, 'variant', oi.variant, 'quantity', oi.quantity, 'selling_price', oi.selling_price,
                 'historical_returned_qty', oi.historical_returned_qty,
                 'con_duoc_tra', public._rma_remaining(oi.order_id, oi.line_no, null)) order by oi.line_no), '[]'::jsonb)
             from public.order_item oi join public.product p on p.product_id = oi.product_id where oi.order_id = o.order_id),
    'gia_tri_hang', (select sum(quantity * selling_price) from public.order_item where order_id = o.order_id),
    'giao_nhan', (select to_jsonb(df) || jsonb_build_object('verified_by_name', s.full_name)
                  from public.delivery_fact df join public.staff s on s.staff_id = df.verified_by where df.order_id = o.order_id),
    'thanh_toan', (select to_jsonb(pf) || jsonb_build_object('verified_by_name', s.full_name)
                   from public.payment_fact pf join public.staff s on s.staff_id = pf.verified_by where pf.order_id = o.order_id),
    'yeu_cau', (select coalesce(jsonb_agg(jsonb_build_object('request_id', r.request_id, 'request_type', r.request_type,
                   'status', r.status, 'created_at', r.created_at) order by r.created_at desc), '[]'::jsonb)
                from public.rma_request r where r.order_id = o.order_id)
  );
end $$;

-- P2 · 2.3 Kiểm tra điều kiện "tự cập nhật khi nhập liệu" (gọi mỗi khi CSKH sửa form)
create function public.rma_kiem_tra(p_loai text, p_order_id text, p_ly_do text, p_dong jsonb) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare me public.staff; c jsonb;
begin
  me := public._rma_require(array['Customer care','Technical staff']);
  c := public._rma_checks(p_loai, trim(coalesce(p_order_id,'')), nullif(p_ly_do,''), coalesce(p_dong,'[]'::jsonb), null, null);
  return jsonb_build_object('kiem_tra', c, 'ok_tao', public._rma_ok(c, true), 'ok_duyet', public._rma_ok(c, false));
end $$;

-- P6 · 6.3 · FR-39: thống kê loại × trạng thái (đếm theo mã yêu cầu), tỷ lệ trả, lý do hàng đầu, giá trị đã hoàn
create function public.rma_thong_ke(p_tu date default null, p_den date default null) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare me public.staff; v_tu date := coalesce(p_tu, date '2000-01-01'); v_den date := coalesce(p_den, date '2999-12-31');
begin
  me := public._rma_require(array['Customer care','Technical staff']);
  return (
    with r as (
      select * from public.rma_request
      where (created_at at time zone 'Asia/Ho_Chi_Minh')::date between v_tu and v_den
    ), live as (select * from r where status not in ('Withdrawn','Rejected'))
    select jsonb_build_object(
      'tong_yeu_cau', (select count(*) from r),
      'cho_duyet',    (select count(*) from r where status = 'Pending review'),
      'cho_hoan',     (select count(*) from r where status = 'Awaiting refund'),
      'gia_tri_da_hoan', (select coalesce(sum(v.refund_amount),0) from public.refund_voucher v join r on r.request_id = v.request_id where v.status = 'Confirmed'),
      'so_ngay_xu_ly_tb', (select round(avg(extract(epoch from (closed_at - created_at)) / 86400.0)::numeric, 1) from r where status = 'Completed'),
      'ma_tran', (select coalesce(jsonb_agg(jsonb_build_object('loai', request_type, 'trang_thai', status, 'so', n)), '[]'::jsonb)
                  from (select request_type, status, count(*) n from r group by 1, 2) x),
      'ly_do', (select coalesce(jsonb_agg(jsonb_build_object('ly_do', reason_code, 'so', n) order by n desc), '[]'::jsonb)
                from (select reason_code, count(*) n from r group by 1) x),
      'tong_don', (select count(*) from public.sales_order),
      'don_co_tra', (select count(distinct order_id) from live where request_type = 'Return'),
      'don_da_huy', (select count(*) from public.sales_order where is_cancelled),
      'theo_san_pham', (select coalesce(jsonb_agg(to_jsonb(x) order by x.ty_le desc nulls last, x.da_ban desc), '[]'::jsonb) from (
           select p.product_id, coalesce(p.product_name, p.product_id) as product_name, p.category,
                  sum(oi.quantity) as da_ban,
                  coalesce(sum((select sum(ri.requested_qty) from public.rma_item ri join live on live.request_id = ri.request_id
                                where ri.order_id = oi.order_id and ri.line_no = oi.line_no and live.request_type = 'Return')), 0) as yeu_cau_tra,
                  coalesce(sum(oi.historical_returned_qty), 0) as tra_lich_su,
                  round(100.0 * coalesce(sum((select sum(ri.requested_qty) from public.rma_item ri join live on live.request_id = ri.request_id
                                where ri.order_id = oi.order_id and ri.line_no = oi.line_no and live.request_type = 'Return')), 0)
                        / nullif(sum(oi.quantity), 0), 1) as ty_le
           from public.order_item oi join public.product p on p.product_id = oi.product_id
           group by p.product_id, p.product_name, p.category
           order by 7 desc nulls last limit 15) x)
    )
  );
end $$;

-- FR-38 · UC22: xem lịch sử thao tác tự động (không có nút sửa)
create function public.rma_nhat_ky(p_tu date default null, p_den date default null, p_tim text default null) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare me public.staff;
begin
  me := public._rma_require(array['Customer care','Technical staff']);
  return (select coalesce(jsonb_agg(to_jsonb(x) order by x.log_id desc), '[]'::jsonb) from (
    select l.log_id, l.acted_at, l.request_id, l.draft_id, l.order_id, l.action, l.from_status, l.to_status, l.detail,
           coalesce(s.full_name, 'Khách hàng / hệ thống') as actor, s.role as actor_role
    from public.action_log l left join public.staff s on s.staff_id = l.actor_id
    where (p_tu is null or (l.acted_at at time zone 'Asia/Ho_Chi_Minh')::date >= p_tu)
      and (p_den is null or (l.acted_at at time zone 'Asia/Ho_Chi_Minh')::date <= p_den)
      and (nullif(trim(coalesce(p_tim,'')),'') is null or l.request_id ilike '%'||trim(p_tim)||'%'
           or l.draft_id ilike '%'||trim(p_tim)||'%' or l.order_id ilike '%'||trim(p_tim)||'%' or l.action ilike '%'||trim(p_tim)||'%')
    order by l.log_id desc limit 500) x);
end $$;

-- -------------------------------------------------------------------------------------
-- 5. CSKH (Customer care) · P1, P2, P3, P4 (4.3), P5 (5.4), P7, P8 (tiếp nhận)
-- -------------------------------------------------------------------------------------

-- P1 · 1.1 · FR-03: nhập đơn gốc từ mẫu CSV
-- Cột: source, order_id, line_id, customer_id, product_id, variant, quantity, line_price, order_date,
--      source_status, historical_returned_qty  (+ product_name, category: tùy chọn)
create function public.cskh_nhap_csv(p_rows jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.staff; e jsonb; i int := 0; errs text[] := '{}'; v_date date; v_ds text;
        n_orders int := 0; n_lines int := 0; n_skip int := 0; o record;
begin
  me := public._rma_require(array['Customer care','Technical staff']);
  if p_rows is null or jsonb_typeof(p_rows) <> 'array' or jsonb_array_length(p_rows) = 0 then
    raise exception 'File CSV không có dòng dữ liệu nào.';
  end if;
  if jsonb_array_length(p_rows) > 20000 then raise exception 'Mỗi lần nhập tối đa 20.000 dòng.'; end if;

  drop table if exists _imp;
  create temp table _imp (rn int, source text, order_id text, line_no int, customer_id text, product_id text, product_name text,
                          category text, variant text, quantity int, line_price numeric, order_date date, source_status text, hist int) on commit drop;

  for e in select * from jsonb_array_elements(p_rows) loop
    i := i + 1;
    if cardinality(errs) >= 30 then exit; end if;
    if coalesce(e->>'source','') not in ('DMC','DataCo') then errs := errs || format('Dòng %s: source phải là DMC hoặc DataCo', i); continue; end if;
    if nullif(trim(e->>'order_id'),'') is null or length(trim(e->>'order_id')) > 20 then errs := errs || format('Dòng %s: thiếu order_id (≤ 20 ký tự)', i); continue; end if;
    if coalesce(e->>'line_id','') !~ '^[0-9]{1,4}$' or (e->>'line_id')::int = 0 then errs := errs || format('Dòng %s: line_id phải là số nguyên dương', i); continue; end if;
    if nullif(trim(e->>'customer_id'),'') is null or length(trim(e->>'customer_id')) > 20 then errs := errs || format('Dòng %s: thiếu customer_id', i); continue; end if;
    if nullif(trim(e->>'product_id'),'') is null or length(trim(e->>'product_id')) > 20 then errs := errs || format('Dòng %s: thiếu product_id', i); continue; end if;
    if coalesce(e->>'quantity','') !~ '^[0-9]{1,6}$' or (e->>'quantity')::int = 0 then errs := errs || format('Dòng %s: quantity phải là số nguyên dương', i); continue; end if;
    if coalesce(e->>'line_price','') !~ '^[0-9]+(\.[0-9]{1,2})?$' then errs := errs || format('Dòng %s: line_price phải là số ≥ 0 (dấu chấm thập phân)', i); continue; end if;
    if coalesce(nullif(e->>'historical_returned_qty',''),'0') !~ '^[0-9]{1,6}$'
       or coalesce(nullif(e->>'historical_returned_qty',''),'0')::int > (e->>'quantity')::int then
      errs := errs || format('Dòng %s: historical_returned_qty phải từ 0 đến quantity', i); continue;
    end if;
    v_ds := trim(coalesce(e->>'order_date',''));
    begin
      if v_ds ~ '^\d{4}-\d{2}-\d{2}$' then v_date := to_date(v_ds, 'YYYY-MM-DD');
      elsif v_ds ~ '^\d{1,2}/\d{1,2}/\d{4}$' then v_date := to_date(v_ds, 'DD/MM/YYYY');
      else raise exception 'x'; end if;
    exception when others then
      errs := errs || format('Dòng %s: order_date phải dạng YYYY-MM-DD hoặc DD/MM/YYYY', i); continue;
    end;
    insert into _imp values (i, e->>'source', trim(e->>'order_id'), (e->>'line_id')::int, trim(e->>'customer_id'), trim(e->>'product_id'),
                             nullif(trim(e->>'product_name'),''), nullif(trim(e->>'category'),''), nullif(trim(e->>'variant'),''),
                             (e->>'quantity')::int, (e->>'line_price')::numeric, v_date, nullif(trim(e->>'source_status'),''),
                             coalesce(nullif(e->>'historical_returned_qty',''),'0')::int);
  end loop;

  for o in select order_id from _imp group by order_id
           having count(distinct customer_id) > 1 or count(distinct order_date) > 1 or count(distinct source) > 1 or count(*) <> count(distinct line_no) loop
    errs := errs || format('Đơn %s: các dòng không thống nhất customer_id/order_date/source hoặc trùng line_id', o.order_id);
  end loop;
  if cardinality(errs) > 0 then
    return jsonb_build_object('ok', false, 'loi', to_jsonb(errs), 'so_dong_file', jsonb_array_length(p_rows));
  end if;

  select count(distinct order_id) into n_skip from _imp where order_id in (select order_id from public.sales_order);
  delete from _imp where order_id in (select order_id from public.sales_order);

  insert into public.customer(customer_id) select distinct customer_id from _imp on conflict do nothing;
  insert into public.product as pr (product_id, product_name, category)
    select distinct on (product_id) product_id, product_name, category from _imp order by product_id, product_name nulls last
  on conflict (product_id) do update set product_name = coalesce(pr.product_name, excluded.product_name),
                                         category = coalesce(pr.category, excluded.category);
  insert into public.sales_order(order_id, customer_id, order_date, source, source_status)
    select distinct on (order_id) order_id, customer_id, order_date, source, source_status from _imp order by order_id, rn;
  get diagnostics n_orders = row_count;
  insert into public.order_item(order_id, line_no, product_id, variant, quantity, selling_price, historical_returned_qty)
    select order_id, line_no, product_id, variant, quantity, round(line_price / quantity, 2), hist from _imp;
  get diagnostics n_lines = row_count;

  perform public._rma_log(null, null, null, 'Nhập đơn gốc từ CSV (FR-03)', null, null, me.staff_id,
                          format('%s đơn, %s dòng hàng; bỏ qua %s đơn đã có', n_orders, n_lines, n_skip));
  return jsonb_build_object('ok', true, 'so_dong_file', jsonb_array_length(p_rows), 'don_moi', n_orders, 'dong_moi', n_lines, 'don_bo_qua', n_skip);
end $$;

-- UC05 · FR-06: ghi dữ kiện giao nhận đã xác minh với kho (bàn giao, ngày khách nhận)
create function public.cskh_ghi_giao_nhan(p_order_id text, p_trang_thai text, p_ngay_nhan date default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.staff; o public.sales_order; v_old public.delivery_fact;
begin
  me := public._rma_require(array['Customer care']);
  select * into o from public.sales_order where order_id = trim(coalesce(p_order_id,'')) for update;
  if o.order_id is null then raise exception 'Không tìm thấy đơn hàng "%".', p_order_id; end if;
  if o.is_cancelled then raise exception 'Đơn % đã hủy, không ghi thêm dữ kiện giao nhận.', o.order_id; end if;
  if p_trang_thai not in ('Still in warehouse','Handed over') then raise exception 'Trạng thái bàn giao phải là "Còn trong kho" hoặc "Đã bàn giao".'; end if;
  if p_trang_thai = 'Still in warehouse' and p_ngay_nhan is not null then raise exception 'Đơn còn trong kho thì chưa có ngày khách nhận.'; end if;
  if p_ngay_nhan is not null and p_ngay_nhan < o.order_date then
    raise exception 'Ngày khách nhận (%) không được trước ngày đặt hàng (%).', to_char(p_ngay_nhan,'DD/MM/YYYY'), to_char(o.order_date,'DD/MM/YYYY');
  end if;
  if p_ngay_nhan is not null and p_ngay_nhan > public._rma_today() then raise exception 'Ngày khách nhận không được ở tương lai.'; end if;
  select * into v_old from public.delivery_fact where order_id = o.order_id;
  insert into public.delivery_fact(order_id, handover_status, received_date, verified_by, verified_at)
  values (o.order_id, p_trang_thai, p_ngay_nhan, me.staff_id, now())
  on conflict (order_id) do update set handover_status = excluded.handover_status, received_date = excluded.received_date,
                                       verified_by = excluded.verified_by, verified_at = excluded.verified_at;
  perform public._rma_log(null, null, o.order_id, 'Ghi dữ kiện giao nhận đã xác minh (UC05)', null, null, me.staff_id,
     format('%s%s%s', p_trang_thai, coalesce(', khách nhận ' || to_char(p_ngay_nhan,'DD/MM/YYYY'), ''),
            case when v_old.order_id is not null then format(' (trước đó: %s%s)', v_old.handover_status, coalesce(', ' || to_char(v_old.received_date,'DD/MM/YYYY'), '')) else '' end));
  return jsonb_build_object('ok', true);
end $$;

-- P8 (tiếp nhận) · FR-42: danh sách bản nháp chatbot
create function public.cskh_ds_ban_nhap(p_trang_thai text default 'Awaiting staff intake') returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare me public.staff;
begin
  me := public._rma_require(array['Customer care','Technical staff']);
  return (select coalesce(jsonb_agg(to_jsonb(x) order by x.created_at desc), '[]'::jsonb) from (
    select d.*, (select count(*) from public.evidence_photo p where p.draft_id = d.draft_id) as so_anh,
           (select r.request_id from public.rma_request r where r.draft_id = d.draft_id) as request_id,
           (select full_name from public.staff where staff_id = d.accepted_by) as accepted_by_name,
           exists (select 1 from public.sales_order o where o.order_id = trim(d.stated_order_code)) as don_ton_tai
    from public.chatbot_draft d
    where nullif(p_trang_thai,'') is null or d.status = p_trang_thai
    order by d.created_at desc limit 300) x);
end $$;

create function public.cskh_chi_tiet_ban_nhap(p_draft_id text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare me public.staff; d public.chatbot_draft;
begin
  me := public._rma_require(array['Customer care','Technical staff']);
  select * into d from public.chatbot_draft where draft_id = upper(trim(p_draft_id));
  if d.draft_id is null then raise exception 'Không tìm thấy bản nháp %.', p_draft_id; end if;
  return jsonb_build_object(
    'ban_nhap', to_jsonb(d),
    'anh', (select coalesce(jsonb_agg(jsonb_build_object('photo_id', p.photo_id, 'file_path', p.file_path, 'size_kb', p.size_kb, 'uploaded_at', p.uploaded_at) order by p.photo_id), '[]'::jsonb)
            from public.evidence_photo p where p.draft_id = d.draft_id),
    'yeu_cau', (select r.request_id from public.rma_request r where r.draft_id = d.draft_id),
    'don_ton_tai', exists (select 1 from public.sales_order o where o.order_id = trim(d.stated_order_code))
  );
end $$;

-- UC07 / UC08 · FR-08, FR-09, FR-10, FR-11, FR-15, FR-17–19, FR-22 (+ tiếp nhận bản nháp FR-42)
create function public.cskh_tao_yeu_cau(p_loai text, p_order_id text, p_ly_do text, p_ghi_chu text, p_dong jsonb,
                                        p_draft_id text default null, p_anh jsonb default '[]'::jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare me public.staff; o public.sales_order; d public.chatbot_draft; c jsonb; v_id text; e jsonb; n int;
begin
  me := public._rma_require(array['Customer care']);
  if p_loai not in ('Cancellation','Return') then raise exception 'Hãy chọn loại yêu cầu: Hủy đơn hoặc Trả hàng.'; end if;
  select * into o from public.sales_order where order_id = trim(coalesce(p_order_id,'')) for update;   -- khóa đơn: tránh hai người giữ cùng số lượng
  if o.order_id is null then raise exception 'Không tìm thấy đơn hàng "%".', p_order_id; end if;
  if p_loai = 'Return' and coalesce(p_ly_do,'') not in ('Damaged','Wrong item','Not as described','Changed mind') then
    raise exception 'Lý do trả hàng phải là: Hàng lỗi, Giao sai hàng, Không đúng mô tả hoặc Đổi ý.';
  end if;
  if p_loai = 'Cancellation' and coalesce(p_ly_do,'') not in ('Changed mind','Delivery too slow','Ordered twice') then
    raise exception 'Lý do hủy đơn phải là: Đổi ý, Giao quá chậm hoặc Đặt trùng đơn.';
  end if;
  if p_loai = 'Cancellation' then
    p_dong := '[]'::jsonb;
    if p_draft_id is not null then raise exception 'Bản nháp chatbot chỉ dùng để tạo yêu cầu trả hàng.'; end if;
  end if;

  c := public._rma_checks(p_loai, o.order_id, p_ly_do, coalesce(p_dong,'[]'::jsonb), null, null);
  if not public._rma_ok(c, true) then
    raise exception 'Chưa tạo được yêu cầu — %', public._rma_fail(c, true);
  end if;

  if nullif(trim(coalesce(p_draft_id,'')),'') is not null then
    select * into d from public.chatbot_draft where draft_id = upper(trim(p_draft_id)) for update;
    if d.draft_id is null then raise exception 'Không tìm thấy bản nháp %.', p_draft_id; end if;
    if d.status <> 'Awaiting staff intake' then raise exception 'Bản nháp % đã được tiếp nhận trước đó.', d.draft_id; end if;
  end if;

  v_id := 'RQ-' || to_char(nextval('public.rq_seq'), 'FM0000');
  insert into public.rma_request(request_id, request_type, order_id, reason_code, reason_note, draft_id, policy_version, created_by)
  values (v_id, p_loai, o.order_id, p_ly_do, nullif(trim(coalesce(p_ghi_chu,'')),''), d.draft_id,
          (public._rma_policy()).policy_version, me.staff_id);
  for e in select * from jsonb_array_elements(coalesce(p_dong,'[]'::jsonb)) loop
    insert into public.rma_item(request_id, order_id, line_no, requested_qty) values (v_id, o.order_id, (e->>'line_no')::int, (e->>'qty')::int);
  end loop;
  if d.draft_id is not null then
    update public.chatbot_draft set status = 'Accepted', accepted_by = me.staff_id, accepted_at = now() where draft_id = d.draft_id;
    perform public._rma_log(null, d.draft_id, o.order_id, 'CSKH tiếp nhận bản nháp (FR-42)', 'Awaiting staff intake', 'Accepted', me.staff_id,
                            'Đã xác minh đơn ' || o.order_id || ', tạo ' || v_id);
  end if;
  n := public._rma_attach(p_anh, 'requests', 'Customer care', null, v_id, me.staff_id);
  perform public._rma_log(v_id, d.draft_id, o.order_id,
          case when p_loai = 'Return' then 'Tạo yêu cầu trả hàng (UC08)' else 'Tạo yêu cầu hủy đơn (UC07)' end,
          null, 'Pending review', me.staff_id,
          case when public._rma_ok(c, false) then 'Đủ điều kiện để xem xét' else 'Cảnh báo lúc tiếp nhận — ' || public._rma_fail(c, false) end
          || case when n > 0 then format('; %s ảnh', n) else '' end);
  return jsonb_build_object('request_id', v_id, 'kiem_tra', c);
end $$;

-- UC10 · FR-16: rút yêu cầu khi còn Chờ duyệt
create function public.cskh_rut_yeu_cau(p_request_id text, p_ly_do text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.staff; r public.rma_request;
begin
  me := public._rma_require(array['Customer care']);
  select * into r from public.rma_request where request_id = upper(trim(p_request_id)) for update;
  if r.request_id is null then raise exception 'Không tìm thấy yêu cầu %.', p_request_id; end if;
  if r.status <> 'Pending review' then raise exception 'Chỉ rút được yêu cầu đang Chờ duyệt; % đang ở trạng thái "%" (FR-16).', r.request_id, r.status; end if;
  if length(trim(coalesce(p_ly_do,''))) < 3 then raise exception 'Hãy nhập lý do rút yêu cầu.'; end if;
  update public.rma_request set status = 'Withdrawn', decision_note = trim(p_ly_do), decided_by = me.staff_id, decided_at = now()
   where request_id = r.request_id;
  perform public._rma_log(r.request_id, null, r.order_id, 'Rút yêu cầu (FR-16)', r.status, 'Withdrawn', me.staff_id, trim(p_ly_do));
  return jsonb_build_object('status', 'Withdrawn');
end $$;

-- UC25 · P7: đánh giá rủi ro (cảnh báo cho CSKH khi xem xét)
create function public.cskh_danh_gia_rui_ro(p_request_id text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.staff; r public.rma_request; a public.risk_assessment;
begin
  me := public._rma_require(array['Customer care','Technical staff']);
  select * into r from public.rma_request where request_id = upper(trim(p_request_id));
  if r.request_id is null then raise exception 'Không tìm thấy yêu cầu %.', p_request_id; end if;
  if r.request_type <> 'Return' then raise exception 'Đánh giá rủi ro (FR-41) chỉ áp dụng cho yêu cầu trả hàng.'; end if;
  a := public._rma_risk(r.request_id);
  perform public._rma_log(r.request_id, null, r.order_id, 'Đánh giá rủi ro khách hàng (FR-41)', null, null, me.staff_id, a.risk_level || ' — ' || a.explanation);
  return to_jsonb(a);
end $$;

-- UC13 · FR-23 (duyệt hủy), FR-24 (duyệt trả): kiểm tra lại toàn bộ điều kiện rồi mới chuyển trạng thái
create function public.cskh_duyet(p_request_id text, p_ghi_chu text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.staff; r public.rma_request; o public.sales_order; pf public.payment_fact; c jsonb; v_dong jsonb; v_new text; v_detail text;
begin
  me := public._rma_require(array['Customer care']);
  select * into r from public.rma_request where request_id = upper(trim(p_request_id)) for update;
  if r.request_id is null then raise exception 'Không tìm thấy yêu cầu %.', p_request_id; end if;
  select * into o from public.sales_order where order_id = r.order_id for update;
  if r.status <> 'Pending review' then raise exception 'Chỉ duyệt được yêu cầu đang Chờ duyệt; % đang ở trạng thái "%".', r.request_id, r.status; end if;
  select coalesce(jsonb_agg(jsonb_build_object('line_no', line_no, 'qty', requested_qty)), '[]'::jsonb) into v_dong
    from public.rma_item where request_id = r.request_id;
  c := public._rma_checks(r.request_type, r.order_id, r.reason_code, v_dong, r.request_id, (r.created_at at time zone 'Asia/Ho_Chi_Minh')::date);
  if not public._rma_ok(c, false) then
    raise exception 'Chưa duyệt được — %', public._rma_fail(c, false);
  end if;

  if r.request_type = 'Return' then
    if not exists (select 1 from public.risk_assessment where request_id = r.request_id) then
      perform public._rma_risk(r.request_id);
    end if;
    v_new := 'Awaiting returned goods';
    v_detail := 'Chờ khách gửi hàng hoàn; chưa đánh dấu hoàn tiền';
  else
    update public.sales_order set is_cancelled = true where order_id = o.order_id;
    select * into pf from public.payment_fact where order_id = o.order_id;
    if pf.order_id is null then
      v_new := 'Awaiting refund'; v_detail := 'Đơn đã hủy; chưa rõ thanh toán → Kế toán xác minh (FR-23)';
    elsif pf.collected_amount > 0 then
      v_new := 'Awaiting refund'; v_detail := format('Đơn đã hủy; đã thu %s đ → chờ hoàn tiền (FR-23)', public._rma_vnd(pf.collected_amount));
    else
      v_new := 'Ready to close'; v_detail := 'Đơn đã hủy; đã xác minh chưa thu tiền → sẵn sàng đóng (FR-23)';
    end if;
  end if;
  update public.rma_request set status = v_new, decided_by = me.staff_id, decided_at = now(),
         decision_note = nullif(trim(coalesce(p_ghi_chu,'')),'')
   where request_id = r.request_id;
  perform public._rma_log(r.request_id, null, r.order_id,
          case when r.request_type = 'Return' then 'Duyệt trả hàng (FR-24)' else 'Duyệt hủy đơn (FR-23)' end,
          r.status, v_new, me.staff_id, v_detail || coalesce('. Ghi chú: ' || nullif(trim(coalesce(p_ghi_chu,'')),''), ''));
  return jsonb_build_object('status', v_new, 'chi_tiet', v_detail);
end $$;

-- UC13 · FR-25: từ chối, bắt buộc có lý do; số lượng đang giữ tự được giải phóng
create function public.cskh_tu_choi(p_request_id text, p_ly_do text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.staff; r public.rma_request;
begin
  me := public._rma_require(array['Customer care']);
  select * into r from public.rma_request where request_id = upper(trim(p_request_id)) for update;
  if r.request_id is null then raise exception 'Không tìm thấy yêu cầu %.', p_request_id; end if;
  if r.status <> 'Pending review' then raise exception 'Chỉ từ chối được yêu cầu đang Chờ duyệt; % đang ở trạng thái "%".', r.request_id, r.status; end if;
  if length(trim(coalesce(p_ly_do,''))) < 5 then raise exception 'Bắt buộc nhập lý do từ chối (ít nhất 5 ký tự) (FR-25).'; end if;
  if r.request_type = 'Return' and not exists (select 1 from public.risk_assessment where request_id = r.request_id) then
    perform public._rma_risk(r.request_id);
  end if;
  update public.rma_request set status = 'Rejected', decision_note = trim(p_ly_do), decided_by = me.staff_id, decided_at = now()
   where request_id = r.request_id;
  perform public._rma_log(r.request_id, null, r.order_id, 'Từ chối yêu cầu (FR-25)', r.status, 'Rejected', me.staff_id,
                          trim(p_ly_do) || case when r.request_type = 'Return' then '. Đã giải phóng số lượng đang giữ.' else '' end);
  return jsonb_build_object('status', 'Rejected');
end $$;

-- UC14 · FR-26: ghi vận đơn hoàn và hãng vận chuyển
create function public.cskh_ghi_van_don(p_request_id text, p_hang text, p_ma_van_don text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.staff; r public.rma_request;
begin
  me := public._rma_require(array['Customer care']);
  select * into r from public.rma_request where request_id = upper(trim(p_request_id)) for update;
  if r.request_id is null then raise exception 'Không tìm thấy yêu cầu %.', p_request_id; end if;
  if r.request_type <> 'Return' or r.status <> 'Awaiting returned goods' then
    raise exception 'Chỉ ghi vận đơn hoàn cho yêu cầu trả hàng đang Chờ nhận hàng hoàn.';
  end if;
  if exists (select 1 from public.inspection_report where request_id = r.request_id) then
    raise exception 'Kho đã nhận kiện hàng, không sửa vận đơn nữa.';
  end if;
  if length(trim(coalesce(p_hang,''))) < 2 or length(trim(p_hang)) > 60 then raise exception 'Hãy nhập tên hãng vận chuyển (2–60 ký tự).'; end if;
  if length(trim(coalesce(p_ma_van_don,''))) < 4 or length(trim(p_ma_van_don)) > 40 then raise exception 'Hãy nhập mã vận đơn (4–40 ký tự).'; end if;
  begin
    insert into public.return_shipment(request_id, carrier_name, waybill_no, recorded_by, recorded_at)
    values (r.request_id, trim(p_hang), upper(trim(p_ma_van_don)), me.staff_id, now())
    on conflict (request_id) do update set carrier_name = excluded.carrier_name, waybill_no = excluded.waybill_no,
                                           recorded_by = excluded.recorded_by, recorded_at = excluded.recorded_at;
  exception when unique_violation then
    raise exception 'Mã vận đơn % của % đã được ghi cho một yêu cầu khác.', upper(trim(p_ma_van_don)), trim(p_hang);
  end;
  perform public._rma_log(r.request_id, null, r.order_id, 'Ghi vận đơn hoàn (FR-26)', null, null, me.staff_id,
                          trim(p_hang) || ' · ' || upper(trim(p_ma_van_don)));
  return jsonb_build_object('ok', true);
end $$;

-- UC17 · FR-31: kết luận xác minh ngoại lệ (bắt buộc ghi căn cứ)
create function public.cskh_ket_luan(p_request_id text, p_ket_luan text, p_huong text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.staff; r public.rma_request; v_new text;
begin
  me := public._rma_require(array['Customer care']);
  select * into r from public.rma_request where request_id = upper(trim(p_request_id)) for update;
  if r.request_id is null then raise exception 'Không tìm thấy yêu cầu %.', p_request_id; end if;
  if r.status <> 'Awaiting verification' then raise exception 'Chỉ kết luận khi hồ sơ đang Chờ xác minh.'; end if;
  if length(trim(coalesce(p_ket_luan,''))) < 10 then raise exception 'Chưa ghi căn cứ thì không kết thúc xác minh được (FR-31). Hãy ghi rõ đã đối chiếu gì (ít nhất 10 ký tự).'; end if;
  if p_huong not in ('continue','reject') then raise exception 'Hãy chọn hướng xử lý: tiếp tục kiểm định hoặc từ chối giải quyết.'; end if;
  update public.inspection_exception set conclusion = trim(p_ket_luan), concluded_by = me.staff_id, concluded_at = now()
   where request_id = r.request_id and concluded_at is null;
  if p_huong = 'continue' then
    v_new := 'Awaiting returned goods';
    update public.rma_request set status = v_new where request_id = r.request_id;
  else
    v_new := 'Rejected';
    update public.rma_request set status = v_new, decision_note = 'Từ chối sau xác minh: ' || trim(p_ket_luan),
           decided_by = me.staff_id, decided_at = now() where request_id = r.request_id;
  end if;
  perform public._rma_log(r.request_id, null, r.order_id,
          case when p_huong = 'continue' then 'Kết luận ngoại lệ: tiếp tục kiểm định (FR-31)' else 'Kết luận ngoại lệ: từ chối giải quyết (FR-31)' end,
          r.status, v_new, me.staff_id, trim(p_ket_luan));
  return jsonb_build_object('status', v_new);
end $$;

-- UC21 · FR-37: đóng hồ sơ khi mọi việc đã xong
create function public.cskh_dong_ho_so(p_request_id text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.staff; r public.rma_request;
begin
  me := public._rma_require(array['Customer care']);
  select * into r from public.rma_request where request_id = upper(trim(p_request_id)) for update;
  if r.request_id is null then raise exception 'Không tìm thấy yêu cầu %.', p_request_id; end if;
  if r.status not in ('Refunded','Ready to close') then
    raise exception 'Chỉ đóng hồ sơ khi đã hoàn tiền hoặc ở trạng thái Sẵn sàng đóng; % đang "%" (FR-37).', r.request_id, r.status;
  end if;
  update public.rma_request set status = 'Completed', closed_at = now() where request_id = r.request_id;
  perform public._rma_log(r.request_id, null, r.order_id, 'Đóng hồ sơ (FR-37)', r.status, 'Completed', me.staff_id, null);
  return jsonb_build_object('status', 'Completed');
end $$;

-- FR-15: CSKH đính thêm ảnh bằng chứng vào hồ sơ
create function public.cskh_them_anh(p_request_id text, p_anh jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.staff; r public.rma_request; n int;
begin
  me := public._rma_require(array['Customer care']);
  select * into r from public.rma_request where request_id = upper(trim(p_request_id));
  if r.request_id is null then raise exception 'Không tìm thấy yêu cầu %.', p_request_id; end if;
  if r.status in ('Completed','Withdrawn','Rejected') then raise exception 'Hồ sơ đã kết thúc, không thêm ảnh.'; end if;
  n := public._rma_attach(p_anh, 'requests', 'Customer care', null, r.request_id, me.staff_id);
  perform public._rma_log(r.request_id, null, r.order_id, 'Đính kèm ảnh bằng chứng (FR-15)', null, null, me.staff_id, n || ' ảnh');
  return jsonb_build_object('so_anh', n);
end $$;

-- -------------------------------------------------------------------------------------
-- 6. KHO / QC (Warehouse staff) · P4 Receive and inspect returns · UC15–UC18
-- -------------------------------------------------------------------------------------

-- 4.2 · FR-27, FR-28, FR-29: số thực nhận (cho phép 0, không tự chép số yêu cầu), kết quả và hướng xử lý từng dòng
create function public.kho_ghi_nhan(p_request_id text, p_dong jsonb, p_anh jsonb default '[]'::jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.staff; r public.rma_request; ir public.inspection_report; e jsonb; ln int; n int := 0; v_first boolean := false; k int;
begin
  me := public._rma_require(array['Warehouse staff']);
  select * into r from public.rma_request where request_id = upper(trim(p_request_id)) for update;
  if r.request_id is null then raise exception 'Không tìm thấy yêu cầu %.', p_request_id; end if;
  if r.request_type <> 'Return' or r.status <> 'Awaiting returned goods' then
    raise exception 'Chỉ ghi nhận hàng cho yêu cầu trả hàng đang Chờ nhận hàng hoàn (hồ sơ đang "%").', r.status;
  end if;
  select * into ir from public.inspection_report where request_id = r.request_id;
  if ir.finalized_at is not null then raise exception 'Đã chốt kiểm định, không sửa được nữa (FR-32).'; end if;
  if ir.request_id is null then
    insert into public.inspection_report(request_id, received_by, received_at) values (r.request_id, me.staff_id, now());
    v_first := true;
  end if;
  for e in select * from jsonb_array_elements(coalesce(p_dong,'[]'::jsonb)) loop
    if coalesce(e->>'line_no','') !~ '^[0-9]{1,4}$' then raise exception 'Số dòng không hợp lệ.'; end if;
    ln := (e->>'line_no')::int;
    if not exists (select 1 from public.rma_item where request_id = r.request_id and line_no = ln) then
      raise exception 'Dòng % không thuộc yêu cầu %.', ln, r.request_id;
    end if;
    if coalesce(e->>'received_qty','') !~ '^[0-9]{1,6}$' then
      raise exception 'Dòng %: số thực nhận phải là số nguyên ≥ 0 (được phép nhập 0).', ln;
    end if;
    if coalesce(e->>'result','') not in ('Intact','Damaged','Wrong item','Missing parts') then raise exception 'Dòng %: hãy chọn kết quả kiểm tra.', ln; end if;
    if coalesce(e->>'disposition','') not in ('Restock','Quarantine','Send back to customer') then raise exception 'Dòng %: hãy chọn hướng xử lý hàng.', ln; end if;
    if length(coalesce(e->>'note','')) > 500 then raise exception 'Dòng %: ghi chú tối đa 500 ký tự.', ln; end if;
    insert into public.inspection_line(request_id, order_id, line_no, received_qty, result, disposition, note, inspected_by, inspected_at)
    values (r.request_id, r.order_id, ln, (e->>'received_qty')::int, e->>'result', e->>'disposition', nullif(trim(e->>'note'),''), me.staff_id, now())
    on conflict (request_id, order_id, line_no) do update set received_qty = excluded.received_qty, result = excluded.result,
       disposition = excluded.disposition, note = excluded.note, inspected_by = excluded.inspected_by, inspected_at = excluded.inspected_at;
    n := n + 1;
  end loop;
  k := public._rma_attach(p_anh, 'requests', 'Inspection', null, r.request_id, me.staff_id);
  if v_first then
    perform public._rma_log(r.request_id, null, r.order_id, 'Nhận kiện hàng hoàn (UC15)', null, null, me.staff_id, null);
  end if;
  if n > 0 or k > 0 then
    perform public._rma_log(r.request_id, null, r.order_id, 'Ghi số thực nhận, kết quả, hướng xử lý (FR-27–29)', null, null, me.staff_id,
                            format('%s dòng%s', n, case when k > 0 then format(', %s ảnh kiện hàng', k) else '' end));
  end if;
  return jsonb_build_object('so_dong_da_ghi', (select count(*) from public.inspection_line where request_id = r.request_id),
                            'so_dong', (select count(*) from public.rma_item where request_id = r.request_id));
end $$;

-- 4.3 · FR-30: báo bất thường (kiện rỗng, thiếu, sai hàng…) → Chờ xác minh, chặn hoàn tiền
create function public.kho_bao_bat_thuong(p_request_id text, p_loai text, p_mo_ta text, p_line_no int default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.staff; r public.rma_request; ir public.inspection_report; v_new text;
begin
  me := public._rma_require(array['Warehouse staff']);
  select * into r from public.rma_request where request_id = upper(trim(p_request_id)) for update;
  if r.request_id is null then raise exception 'Không tìm thấy yêu cầu %.', p_request_id; end if;
  if r.request_type <> 'Return' or r.status not in ('Awaiting returned goods','Awaiting verification') then
    raise exception 'Chỉ báo bất thường khi đang nhận/kiểm hàng hoàn.';
  end if;
  if coalesce(p_loai,'') not in ('Empty parcel','Quantity mismatch','Wrong item','Damaged','Other') then raise exception 'Hãy chọn loại bất thường.'; end if;
  if length(trim(coalesce(p_mo_ta,''))) < 5 then raise exception 'Hãy mô tả bất thường (ít nhất 5 ký tự).'; end if;
  if p_line_no is not null and not exists (select 1 from public.rma_item where request_id = r.request_id and line_no = p_line_no) then
    raise exception 'Dòng % không thuộc yêu cầu %.', p_line_no, r.request_id;
  end if;
  select * into ir from public.inspection_report where request_id = r.request_id;
  if ir.finalized_at is not null then raise exception 'Đã chốt kiểm định, không báo thêm bất thường.'; end if;
  if ir.request_id is null then
    insert into public.inspection_report(request_id, received_by, received_at) values (r.request_id, me.staff_id, now());
    perform public._rma_log(r.request_id, null, r.order_id, 'Nhận kiện hàng hoàn (UC15)', null, null, me.staff_id, null);
  end if;
  insert into public.inspection_exception(request_id, order_id, line_no, exception_type, description, raised_by)
  values (r.request_id, case when p_line_no is null then null else r.order_id end, p_line_no, p_loai, trim(p_mo_ta), me.staff_id);
  v_new := 'Awaiting verification';
  if r.status <> v_new then update public.rma_request set status = v_new where request_id = r.request_id; end if;
  perform public._rma_log(r.request_id, null, r.order_id, 'Báo bất thường (FR-30)', r.status, v_new, me.staff_id,
                          p_loai || coalesce(' · dòng ' || p_line_no, ' · cả kiện') || ': ' || trim(p_mo_ta));
  return jsonb_build_object('status', v_new);
end $$;

-- 4.4 · FR-32: chốt kiểm định; số chấp nhận ≤ số đúng hàng thực nhận và ≤ số yêu cầu; chốt xong thì khóa
create function public.kho_chot(p_request_id text, p_chap_nhan jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.staff; r public.rma_request; ir public.inspection_report; x record; v_acc int; v_tot int := 0; v_req int := 0; v_new text;
begin
  me := public._rma_require(array['Warehouse staff']);
  select * into r from public.rma_request where request_id = upper(trim(p_request_id)) for update;
  if r.request_id is null then raise exception 'Không tìm thấy yêu cầu %.', p_request_id; end if;
  if r.request_type <> 'Return' or r.status <> 'Awaiting returned goods' then
    raise exception 'Chỉ chốt kiểm định khi hồ sơ đang Chờ nhận hàng hoàn (hiện "%"). Hồ sơ Chờ xác minh cần CSKH kết luận trước.', r.status;
  end if;
  select * into ir from public.inspection_report where request_id = r.request_id;
  if ir.request_id is null then raise exception 'Chưa nhận kiện hàng nên chưa chốt được.'; end if;
  if ir.finalized_at is not null then raise exception 'Hồ sơ đã chốt kiểm định trước đó.'; end if;
  if exists (select 1 from public.inspection_exception where request_id = r.request_id and concluded_at is null) then
    raise exception 'Còn bất thường chưa có kết luận của CSKH.';
  end if;
  for x in select ri.line_no, ri.requested_qty, il.received_qty, il.result
           from public.rma_item ri left join public.inspection_line il
             on il.request_id = ri.request_id and il.order_id = ri.order_id and il.line_no = ri.line_no
           where ri.request_id = r.request_id order by ri.line_no loop
    if x.received_qty is null then raise exception 'Dòng % chưa ghi kết quả kiểm định.', x.line_no; end if;
    select (e->>'accepted_qty') into strict v_acc from jsonb_array_elements(coalesce(p_chap_nhan,'[]'::jsonb)) e
     where (e->>'line_no') = x.line_no::text and coalesce(e->>'accepted_qty','') ~ '^[0-9]{1,6}$';
    if v_acc > x.received_qty then raise exception 'Dòng %: số chấp nhận % lớn hơn số thực nhận %.', x.line_no, v_acc, x.received_qty; end if;
    if v_acc > x.requested_qty then raise exception 'Dòng %: số chấp nhận % lớn hơn số khách yêu cầu %.', x.line_no, v_acc, x.requested_qty; end if;
    if x.result = 'Wrong item' and v_acc > 0 then raise exception 'Dòng %: kết quả "Sai hàng" thì không có hàng đúng để chấp nhận (nhập 0).', x.line_no; end if;
    update public.inspection_line set accepted_qty = v_acc where request_id = r.request_id and line_no = x.line_no;
    v_tot := v_tot + v_acc; v_req := v_req + x.requested_qty;
  end loop;
  update public.inspection_report set finalized_by = me.staff_id, finalized_at = now() where request_id = r.request_id;
  if v_tot > 0 then
    v_new := 'Awaiting refund';
    update public.rma_request set status = v_new where request_id = r.request_id;
  else
    v_new := 'Completed';
    update public.rma_request set status = v_new, closed_at = now() where request_id = r.request_id;
  end if;
  perform public._rma_log(r.request_id, null, r.order_id, 'Chốt kiểm định (FR-32)', r.status, v_new, me.staff_id,
                          format('Chấp nhận %s/%s sản phẩm', v_tot, v_req));
  return jsonb_build_object('status', v_new, 'chap_nhan', v_tot);
exception
  when no_data_found then raise exception 'Hãy nhập số chấp nhận (số nguyên ≥ 0) cho mọi dòng hàng.';
  when too_many_rows then raise exception 'Mỗi dòng chỉ nhập một số chấp nhận.';
end $$;

-- -------------------------------------------------------------------------------------
-- 7. KẾ TOÁN (Accountant) · P5 Record refunds and close cases · UC06, UC19, UC20
-- -------------------------------------------------------------------------------------

-- 5.1 · UC06 · FR-07: ghi dữ kiện thanh toán đã xác minh
create function public.kt_ghi_thanh_toan(p_order_id text, p_so_tien numeric, p_phuong_thuc text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.staff; o public.sales_order; v_old public.payment_fact; v_hoan numeric;
begin
  me := public._rma_require(array['Accountant']);
  select * into o from public.sales_order where order_id = trim(coalesce(p_order_id,'')) for update;
  if o.order_id is null then raise exception 'Không tìm thấy đơn hàng "%".', p_order_id; end if;
  if p_so_tien is null or p_so_tien < 0 or p_so_tien > 10000000000 then raise exception 'Số tiền đã thu phải là số ≥ 0.'; end if;
  if coalesce(p_phuong_thuc,'') not in ('COD','Card','E-wallet','Bank') then raise exception 'Hãy chọn phương thức thanh toán.'; end if;
  select coalesce(sum(v.refund_amount),0) into v_hoan from public.refund_voucher v join public.rma_request r on r.request_id = v.request_id
   where r.order_id = o.order_id;
  if p_so_tien < v_hoan then
    raise exception 'Số đã thu (% đ) không được nhỏ hơn tổng tiền đã/đang hoàn của đơn (% đ).', public._rma_vnd(p_so_tien), public._rma_vnd(v_hoan);
  end if;
  select * into v_old from public.payment_fact where order_id = o.order_id;
  insert into public.payment_fact(order_id, collected_amount, payment_method, verified_by, verified_at)
  values (o.order_id, round(p_so_tien, 2), p_phuong_thuc, me.staff_id, now())
  on conflict (order_id) do update set collected_amount = excluded.collected_amount, payment_method = excluded.payment_method,
                                       verified_by = excluded.verified_by, verified_at = excluded.verified_at;
  perform public._rma_log(null, null, o.order_id, 'Ghi dữ kiện thanh toán đã xác minh (UC06)', null, null, me.staff_id,
          format('%s đ qua %s%s', public._rma_vnd(p_so_tien), p_phuong_thuc,
                 case when v_old.order_id is not null then format(' (trước đó %s đ)', public._rma_vnd(v_old.collected_amount)) else '' end));
  return jsonb_build_object('ok', true);
end $$;

-- 5.2 · FR-33, FR-34, FR-35: đề nghị hoàn trong hạn mức; mỗi yêu cầu tối đa 1 phiếu
create function public.kt_lap_phieu(p_request_id text, p_so_tien numeric, p_can_cu text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.staff; r public.rma_request; hm jsonb;
begin
  me := public._rma_require(array['Accountant']);
  select * into r from public.rma_request where request_id = upper(trim(p_request_id)) for update;
  if r.request_id is null then raise exception 'Không tìm thấy yêu cầu %.', p_request_id; end if;
  perform 1 from public.sales_order where order_id = r.order_id for update;
  if r.status <> 'Awaiting refund' then raise exception 'Chỉ lập phiếu cho hồ sơ đang Chờ hoàn tiền (FR-33).'; end if;
  if exists (select 1 from public.refund_voucher where request_id = r.request_id) then
    raise exception 'Yêu cầu % đã có phiếu hoàn; mỗi yêu cầu tối đa 1 phiếu (FR-35).', r.request_id;
  end if;
  hm := public._rma_han_muc(r.request_id);
  if not (hm->>'ok')::boolean then raise exception 'Chưa lập được phiếu — %', hm->>'ly_do'; end if;
  if p_so_tien is null or p_so_tien <= 0 then raise exception 'Số tiền hoàn phải lớn hơn 0.'; end if;
  if p_so_tien > (hm->>'han_muc')::numeric then
    raise exception 'Số tiền đề nghị % đ vượt hạn mức còn được hoàn % đ (FR-34).',
      public._rma_vnd(p_so_tien), public._rma_vnd((hm->>'han_muc')::numeric);
  end if;
  if length(trim(coalesce(p_can_cu,''))) < 5 then raise exception 'Hãy ghi căn cứ tính số tiền hoàn.'; end if;
  insert into public.refund_voucher(request_id, refund_amount, basis_note, prepared_by) values (r.request_id, round(p_so_tien,2), trim(p_can_cu), me.staff_id);
  perform public._rma_log(r.request_id, null, r.order_id, 'Lập phiếu hoàn — Chờ xác nhận (FR-33–35)', null, null, me.staff_id,
                          public._rma_vnd(p_so_tien) || ' đ · ' || trim(p_can_cu));
  return jsonb_build_object('ok', true);
end $$;

-- 5.3 · FR-36: xác nhận khoản hoàn đã chuyển (ngoài hệ thống) bằng số chứng từ
create function public.kt_xac_nhan(p_request_id text, p_so_chung_tu text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.staff; r public.rma_request; v public.refund_voucher; hm jsonb;
begin
  me := public._rma_require(array['Accountant']);
  select * into r from public.rma_request where request_id = upper(trim(p_request_id)) for update;
  if r.request_id is null then raise exception 'Không tìm thấy yêu cầu %.', p_request_id; end if;
  perform 1 from public.sales_order where order_id = r.order_id for update;
  if r.status <> 'Awaiting refund' then raise exception 'Hồ sơ không ở trạng thái Chờ hoàn tiền.'; end if;
  select * into v from public.refund_voucher where request_id = r.request_id for update;
  if v.voucher_id is null or v.status <> 'Pending confirmation' then raise exception 'Chưa có phiếu hoàn đang chờ xác nhận.'; end if;
  if length(trim(coalesce(p_so_chung_tu,''))) < 3 or length(trim(p_so_chung_tu)) > 40 then
    raise exception 'Hãy nhập số chứng từ / mã giao dịch chuyển tiền (3–40 ký tự).';
  end if;
  hm := public._rma_han_muc(r.request_id);
  if not (hm->>'ok')::boolean or v.refund_amount > (hm->>'han_muc')::numeric then
    raise exception 'Phiếu % đ không còn nằm trong hạn mức hiện tại (FR-34). %', public._rma_vnd(v.refund_amount), coalesce(hm->>'ly_do','');
  end if;
  update public.refund_voucher set status = 'Confirmed', external_ref = trim(p_so_chung_tu), confirmed_by = me.staff_id, confirmed_at = now()
   where voucher_id = v.voucher_id;
  update public.rma_request set status = 'Refunded' where request_id = r.request_id;
  perform public._rma_log(r.request_id, null, r.order_id, 'Xác nhận hoàn tiền (FR-36)', r.status, 'Refunded', me.staff_id,
                          public._rma_vnd(v.refund_amount) || ' đ · chứng từ ' || trim(p_so_chung_tu));
  return jsonb_build_object('status', 'Refunded');
end $$;

-- K-06: đã xác minh chưa thu tiền → không lập phiếu, chuyển Sẵn sàng đóng
create function public.kt_chua_thu(p_request_id text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.staff; r public.rma_request; pf public.payment_fact;
begin
  me := public._rma_require(array['Accountant']);
  select * into r from public.rma_request where request_id = upper(trim(p_request_id)) for update;
  if r.request_id is null then raise exception 'Không tìm thấy yêu cầu %.', p_request_id; end if;
  if r.status <> 'Awaiting refund' then raise exception 'Hồ sơ không ở trạng thái Chờ hoàn tiền.'; end if;
  if exists (select 1 from public.refund_voucher where request_id = r.request_id) then raise exception 'Hồ sơ đã có phiếu hoàn.'; end if;
  select * into pf from public.payment_fact where order_id = r.order_id;
  if pf.order_id is null then raise exception 'Hãy ghi dữ kiện thanh toán đã xác minh (UC06) trước.'; end if;
  if pf.collected_amount > 0 then raise exception 'Đơn đã thu % đ nên phải lập phiếu hoàn.', public._rma_vnd(pf.collected_amount); end if;
  update public.rma_request set status = 'Ready to close' where request_id = r.request_id;
  perform public._rma_log(r.request_id, null, r.order_id, 'Xác minh chưa thu tiền — không lập phiếu', r.status, 'Ready to close', me.staff_id, null);
  return jsonb_build_object('status', 'Ready to close');
end $$;

-- -------------------------------------------------------------------------------------
-- 8. QUẢN TRỊ IT (Technical staff) · P6 (6.2) · UC27: tài khoản và chính sách
-- -------------------------------------------------------------------------------------

create function public.it_ds_nhan_vien() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare me public.staff;
begin
  me := public._rma_require(array['Technical staff']);
  return (select coalesce(jsonb_agg(to_jsonb(x) order by x.staff_id), '[]'::jsonb) from (
    select s.*, exists (select 1 from auth.users u where lower(u.email) = s.username) as co_dang_nhap
    from public.staff s) x);
end $$;

create function public.it_tao_nhan_vien(p_email text, p_ho_ten text, p_vai_tro text, p_mat_khau text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.staff; v_email text := lower(trim(coalesce(p_email,''))); v_id int; v_login boolean := false; v_err text;
begin
  me := public._rma_require(array['Technical staff']);
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Email không hợp lệ.'; end if;
  if exists (select 1 from public.staff where username = v_email) then raise exception 'Email % đã có tài khoản nhân viên.', v_email; end if;
  if length(trim(coalesce(p_ho_ten,''))) < 2 then raise exception 'Hãy nhập họ tên.'; end if;
  if coalesce(p_vai_tro,'') not in ('Customer care','Warehouse staff','Accountant','Technical staff') then raise exception 'Hãy chọn vai trò.'; end if;
  if length(coalesce(p_mat_khau,'')) < 8 then raise exception 'Mật khẩu tối thiểu 8 ký tự.'; end if;
  insert into public.staff(username, full_name, role) values (v_email, trim(p_ho_ten), p_vai_tro) returning staff_id into v_id;
  begin
    perform public._rma_tao_dang_nhap(v_email, p_mat_khau);
    v_login := true;
  exception when others then
    v_err := sqlerrm;
  end;
  perform public._rma_log(null, null, null, 'Tạo tài khoản nhân viên (UC27)', null, null, me.staff_id,
                          v_email || ' · ' || public._rma_role_vn(p_vai_tro) || case when v_login then '' else ' · chưa tạo được đăng nhập' end);
  return jsonb_build_object('staff_id', v_id, 'co_dang_nhap', v_login, 'loi_dang_nhap', v_err);
end $$;

create function public.it_cap_nhat_nhan_vien(p_staff_id int, p_vai_tro text, p_kich_hoat boolean) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.staff; s public.staff;
begin
  me := public._rma_require(array['Technical staff']);
  select * into s from public.staff where staff_id = p_staff_id for update;
  if s.staff_id is null then raise exception 'Không tìm thấy nhân viên.'; end if;
  if coalesce(p_vai_tro,'') not in ('Customer care','Warehouse staff','Accountant','Technical staff') then raise exception 'Hãy chọn vai trò.'; end if;
  if s.staff_id = me.staff_id and (p_vai_tro <> s.role or not p_kich_hoat) then
    raise exception 'Không tự đổi vai trò hoặc tự khóa tài khoản đang đăng nhập.';
  end if;
  update public.staff set role = p_vai_tro, is_active = p_kich_hoat where staff_id = s.staff_id;
  perform public._rma_log(null, null, null, 'Cập nhật tài khoản nhân viên (UC27)', null, null, me.staff_id,
          format('%s: %s → %s, %s', s.username, public._rma_role_vn(s.role), public._rma_role_vn(p_vai_tro), case when p_kich_hoat then 'đang hoạt động' else 'đã khóa' end));
  return jsonb_build_object('ok', true);
end $$;

create function public.it_dat_mat_khau(p_staff_id int, p_mat_khau text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.staff; s public.staff;
begin
  me := public._rma_require(array['Technical staff']);
  select * into s from public.staff where staff_id = p_staff_id;
  if s.staff_id is null then raise exception 'Không tìm thấy nhân viên.'; end if;
  if length(coalesce(p_mat_khau,'')) < 8 then raise exception 'Mật khẩu tối thiểu 8 ký tự.'; end if;
  perform public._rma_tao_dang_nhap(s.username, p_mat_khau);
  perform public._rma_log(null, null, null, 'Đặt lại mật khẩu (UC27)', null, null, me.staff_id, s.username);
  return jsonb_build_object('ok', true);
end $$;

create function public.it_ds_chinh_sach() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare me public.staff;
begin
  me := public._rma_require(array['Technical staff','Customer care']);
  return (select coalesce(jsonb_agg(to_jsonb(p) || jsonb_build_object('created_by_name', s.full_name) order by p.policy_version desc), '[]'::jsonb)
          from public.return_policy p join public.staff s on s.staff_id = p.created_by);
end $$;

create function public.it_tao_chinh_sach(p_han_tra int, p_cua_so_rui_ro int, p_high_lan int, p_high_ly_do int, p_medium_lan int) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.staff; v int;
begin
  me := public._rma_require(array['Technical staff']);
  if p_han_tra is null or p_han_tra not between 1 and 90 then raise exception 'Thời hạn trả R phải từ 1 đến 90 ngày.'; end if;
  if p_cua_so_rui_ro is null or p_cua_so_rui_ro not between 1 and 365 then raise exception 'Cửa sổ rủi ro phải từ 1 đến 365 ngày.'; end if;
  if p_high_lan is null or p_high_ly_do is null or p_medium_lan is null or p_high_lan < 1 or p_high_ly_do < 1 or p_medium_lan < 1 then
    raise exception 'Các ngưỡng rủi ro phải là số nguyên dương.';
  end if;
  if p_high_lan < p_medium_lan then raise exception 'Ngưỡng High (số lần) phải ≥ ngưỡng Medium.'; end if;
  update public.return_policy set is_active = false where is_active;
  insert into public.return_policy(return_window_days, risk_window_days, high_min_returns, high_min_reasons, medium_min_returns, is_active, created_by)
  values (p_han_tra, p_cua_so_rui_ro, p_high_lan, p_high_ly_do, p_medium_lan, true, me.staff_id) returning policy_version into v;
  perform public._rma_log(null, null, null, 'Cập nhật chính sách đổi trả (UC27)', null, null, me.staff_id,
          format('Phiên bản %s: R = %s ngày; rủi ro %s ngày, High ≥%s lần & ≥%s lý do, Medium ≥%s lần', v, p_han_tra, p_cua_so_rui_ro, p_high_lan, p_high_ly_do, p_medium_lan));
  return jsonb_build_object('policy_version', v);
end $$;

-- -------------------------------------------------------------------------------------
-- 9. BẢO MẬT: RLS + quyền gọi hàm (NFR-03, NFR-05, NFR-13)
--    Trình duyệt KHÔNG ghi thẳng vào bảng nào; mọi thao tác ghi đi qua hàm RPC ở trên.
--    Quyền đọc (cần cho Realtime) chỉ cấp cho nhân viên đang hoạt động.
-- -------------------------------------------------------------------------------------
do $$
declare t text;
  all_tables text[] := array['staff','return_policy','customer','product','sales_order','order_item','delivery_fact','payment_fact',
    'chatbot_draft','rma_request','rma_item','return_shipment','inspection_report','inspection_line','inspection_exception',
    'evidence_photo','refund_voucher','risk_assessment','action_log'];
begin
  foreach t in array all_tables loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on table public.%I from anon', t);
    execute format('revoke insert, update, delete, truncate, references, trigger on table public.%I from authenticated', t);
    execute format('grant select on table public.%I to authenticated', t);
    if t in ('payment_fact','refund_voucher') then
      execute format('create policy rma_read on public.%I for select to authenticated using ((select public.rma_my_role()) in (''Customer care'',''Accountant'',''Technical staff''))', t);
    elsif t in ('chatbot_draft','risk_assessment') then
      execute format('create policy rma_read on public.%I for select to authenticated using ((select public.rma_my_role()) in (''Customer care'',''Technical staff''))', t);
    else
      execute format('create policy rma_read on public.%I for select to authenticated using ((select public.rma_my_role()) is not null)', t);
    end if;
  end loop;
end $$;
revoke all on sequence public.rq_seq, public.dr_seq from anon, authenticated;

do $$
declare f record;
begin
  for f in
    select p.oid::regprocedure as sig, p.proname
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname ~ '^(_rma_|rma_|kh_|cskh_|kho_|kt_|it_)'
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    if f.proname ~ '^kh_' then
      execute format('grant execute on function %s to anon, authenticated', f.sig);
    elsif f.proname !~ '^_rma_' then
      execute format('grant execute on function %s to authenticated', f.sig);
    end if;
  end loop;
end $$;

-- -------------------------------------------------------------------------------------
-- 10. STORAGE: kho ảnh bằng chứng (riêng tư, chỉ JPG/PNG, ≤ 5 MB — NFR-06)
-- -------------------------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('rma-evidence', 'rma-evidence', false, 5242880, array['image/jpeg','image/png'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

create policy rma_kh_upload on storage.objects for insert to anon, authenticated
  with check (bucket_id = 'rma-evidence' and name ~ '^drafts/[0-9a-f-]{36}\.(jpg|png)$');
create policy rma_staff_upload on storage.objects for insert to authenticated
  with check (bucket_id = 'rma-evidence' and name ~ '^requests/[0-9a-f-]{36}\.(jpg|png)$' and (select public.rma_my_role()) is not null);
create policy rma_staff_read on storage.objects for select to authenticated
  using (bucket_id = 'rma-evidence' and (select public.rma_my_role()) is not null);

-- -------------------------------------------------------------------------------------
-- 11. REALTIME: khách gửi bản nháp / mọi thao tác ghi lịch sử → màn hình nội bộ cập nhật ngay
-- -------------------------------------------------------------------------------------
do $$
begin
  if not exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    create publication supabase_realtime;
  end if;
end $$;
alter publication supabase_realtime add table public.action_log, public.chatbot_draft, public.rma_request;

-- -------------------------------------------------------------------------------------
-- 12. DỮ LIỆU MẪU — tạo bằng chính các hàm nghiệp vụ ở trên (như người dùng thật thao tác)
-- -------------------------------------------------------------------------------------
create function public._rma_seed_as(p_email text) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims', json_build_object('email', p_email, 'role', 'authenticated')::text, true);
end $$;

insert into public.staff(username, full_name, role) values
  ('cskh@example.com',   'Lan (CSKH)',        'Customer care'),
  ('kho@example.com',    'Minh (Kho/QC)',     'Warehouse staff'),
  ('ketoan@example.com', 'Hà (Kế toán)',      'Accountant'),
  ('admin@example.com',  'Quân (Quản trị IT)','Technical staff');
insert into public.return_policy(return_window_days, risk_window_days, high_min_returns, high_min_reasons, medium_min_returns, is_active, created_by)
values (7, 30, 3, 3, 2, true, (select staff_id from public.staff where username = 'admin@example.com'));

do $$
declare
  d date := public._rma_today();
  v jsonb;
  pw text := 'Rma@2026';
  e text;
begin
  -- Tài khoản đăng nhập Supabase Auth cho 4 nhân viên mẫu
  foreach e in array array['cskh@example.com','kho@example.com','ketoan@example.com','admin@example.com'] loop
    begin
      perform public._rma_tao_dang_nhap(e, pw);
    exception when others then
      raise notice 'Không tạo được đăng nhập cho % (%). Hãy tạo thủ công ở Authentication › Users › Add user.', e, sqlerrm;
    end;
  end loop;

  -- FR-03: CSKH nhập đơn gốc bằng mẫu CSV (ngày đặt hàng tính lùi từ hôm nay)
  perform public._rma_seed_as('cskh@example.com');
  v := public.cskh_nhap_csv(jsonb_build_array(
    jsonb_build_object('source','DMC','order_id','a1001','line_id','1','customer_id','C1001','product_id','P01','product_name','Áo sơ mi linen trắng','category','Áo','variant','M','quantity','2','line_price','700000','order_date',to_char(d-6,'YYYY-MM-DD'),'historical_returned_qty','0'),
    jsonb_build_object('source','DMC','order_id','a1001','line_id','2','customer_id','C1001','product_id','P03','product_name','Quần short kaki','category','Quần','variant','30','quantity','1','line_price','290000','order_date',to_char(d-6,'YYYY-MM-DD'),'historical_returned_qty','0'),
    jsonb_build_object('source','DMC','order_id','a1002','line_id','1','customer_id','C1002','product_id','P02','product_name','Đầm maxi hoa nhí','category','Đầm','variant','S','quantity','1','line_price','590000','order_date',to_char(d-8,'YYYY-MM-DD'),'historical_returned_qty','0'),
    jsonb_build_object('source','DMC','order_id','a1002','line_id','2','customer_id','C1002','product_id','P06','product_name','Nón cói đi biển','category','Phụ kiện','variant','','quantity','1','line_price','150000','order_date',to_char(d-8,'YYYY-MM-DD'),'historical_returned_qty','0'),
    jsonb_build_object('source','DMC','order_id','a1003','line_id','1','customer_id','C1003','product_id','P04','product_name','Áo thun cotton basic','category','Áo','variant','L','quantity','3','line_price','540000','order_date',to_char(d-14,'YYYY-MM-DD'),'historical_returned_qty','0'),
    jsonb_build_object('source','DMC','order_id','a1004','line_id','1','customer_id','C1001','product_id','P05','product_name','Chân váy xếp ly','category','Váy','variant','M','quantity','1','line_price','420000','order_date',to_char(d-9,'YYYY-MM-DD'),'historical_returned_qty','0'),
    jsonb_build_object('source','DMC','order_id','a1004','line_id','2','customer_id','C1001','product_id','P07','product_name','Túi tote canvas','category','Phụ kiện','variant','','quantity','1','line_price','250000','order_date',to_char(d-9,'YYYY-MM-DD'),'historical_returned_qty','0'),
    jsonb_build_object('source','DMC','order_id','a1005','line_id','1','customer_id','C1004','product_id','P01','variant','L','quantity','1','line_price','350000','order_date',to_char(d-8,'YYYY-MM-DD'),'historical_returned_qty','0'),
    jsonb_build_object('source','DMC','order_id','a1005','line_id','2','customer_id','C1004','product_id','P04','variant','M','quantity','2','line_price','360000','order_date',to_char(d-8,'YYYY-MM-DD'),'historical_returned_qty','0'),
    jsonb_build_object('source','DMC','order_id','a1006','line_id','1','customer_id','C1005','product_id','P02','variant','M','quantity','1','line_price','590000','order_date',to_char(d-7,'YYYY-MM-DD'),'historical_returned_qty','0'),
    jsonb_build_object('source','DMC','order_id','a1007','line_id','1','customer_id','C1001','product_id','P04','variant','S','quantity','1','line_price','180000','order_date',to_char(d-6,'YYYY-MM-DD'),'historical_returned_qty','0'),
    jsonb_build_object('source','DMC','order_id','a1008','line_id','1','customer_id','C1006','product_id','P03','variant','32','quantity','2','line_price','580000','order_date',to_char(d-2,'YYYY-MM-DD'),'historical_returned_qty','1'),
    jsonb_build_object('source','DataCo','order_id','77201','line_id','1','customer_id','C1006','product_id','P05','variant','S','quantity','1','line_price','420000','order_date',to_char(d-1,'YYYY-MM-DD'),'source_status','PENDING','historical_returned_qty','0'),
    jsonb_build_object('source','DataCo','order_id','77201','line_id','2','customer_id','C1006','product_id','P06','variant','','quantity','1','line_price','150000','order_date',to_char(d-1,'YYYY-MM-DD'),'source_status','PENDING','historical_returned_qty','0'),
    jsonb_build_object('source','DataCo','order_id','77202','line_id','1','customer_id','C1002','product_id','P07','variant','','quantity','2','line_price','500000','order_date',to_char(d-1,'YYYY-MM-DD'),'source_status','PROCESSING','historical_returned_qty','0'),
    jsonb_build_object('source','DataCo','order_id','77203','line_id','1','customer_id','C1003','product_id','P01','variant','S','quantity','1','line_price','350000','order_date',to_char(d-3,'YYYY-MM-DD'),'source_status','ON_HOLD','historical_returned_qty','0')
  ));

  -- UC05: CSKH xác minh giao nhận với kho
  perform public.cskh_ghi_giao_nhan('a1001', 'Handed over', d-3);
  perform public.cskh_ghi_giao_nhan('a1002', 'Handed over', d-4);
  perform public.cskh_ghi_giao_nhan('a1003', 'Handed over', d-10);
  perform public.cskh_ghi_giao_nhan('a1004', 'Handed over', d-5);
  perform public.cskh_ghi_giao_nhan('a1005', 'Handed over', d-4);
  perform public.cskh_ghi_giao_nhan('a1006', 'Handed over', d-3);
  perform public.cskh_ghi_giao_nhan('a1007', 'Handed over', d-2);
  perform public.cskh_ghi_giao_nhan('77201', 'Still in warehouse', null);
  perform public.cskh_ghi_giao_nhan('77203', 'Handed over', null);

  -- UC06: Kế toán xác minh thanh toán
  perform public._rma_seed_as('ketoan@example.com');
  perform public.kt_ghi_thanh_toan('a1001', 990000, 'Card');
  perform public.kt_ghi_thanh_toan('a1002', 740000, 'E-wallet');
  perform public.kt_ghi_thanh_toan('a1003', 540000, 'Bank');
  perform public.kt_ghi_thanh_toan('a1004', 670000, 'Card');
  perform public.kt_ghi_thanh_toan('a1005', 710000, 'COD');
  perform public.kt_ghi_thanh_toan('a1006', 590000, 'Card');
  perform public.kt_ghi_thanh_toan('a1007', 180000, 'E-wallet');
  perform public.kt_ghi_thanh_toan('77201', 570000, 'Card');
  perform public.kt_ghi_thanh_toan('77202', 0, 'COD');

  -- P8: khách gửi 2 bản nháp qua chatbot (vai trò anon)
  perform set_config('request.jwt.claims', '{"role":"anon"}', true);
  perform public.kh_tao_ban_nhap('a1001', '0901 234 567', 'Damaged', 'Áo sơ mi linen trắng (M)', 1, 'Đường may ở tay áo bị bung sau lần mặc đầu tiên.', '[]');
  perform public.kh_tao_ban_nhap('a1002', 'mai.tran@example.com', 'Not as described', 'Đầm maxi hoa nhí (S)', 1, 'Màu thực tế đậm hơn nhiều so với ảnh trên web.', '[]');

  -- CSKH tạo các yêu cầu
  perform public._rma_seed_as('cskh@example.com');
  perform public.cskh_tao_yeu_cau('Return', 'a1002', 'Not as described', 'Tiếp nhận từ chatbot, đã gọi xác nhận với khách', '[{"line_no":1,"qty":1}]', 'DR-0002');  -- RQ-0001
  perform public.cskh_tao_yeu_cau('Return', 'a1003', 'Changed mind', 'Khách nhắn qua Messenger', '[{"line_no":1,"qty":2}]');                                       -- RQ-0002 (quá hạn)
  perform public.cskh_tao_yeu_cau('Return', 'a1004', 'Not as described', 'Chân váy ngắn hơn số đo trên web', '[{"line_no":1,"qty":1}]');                            -- RQ-0003
  perform public.cskh_tao_yeu_cau('Return', 'a1005', 'Damaged', 'Khách gửi ảnh qua Zalo', '[{"line_no":1,"qty":1},{"line_no":2,"qty":1}]');                         -- RQ-0004
  perform public.cskh_tao_yeu_cau('Return', 'a1006', 'Wrong item', 'Giao nhầm size L thay vì M', '[{"line_no":1,"qty":1}]');                                        -- RQ-0005
  perform public.cskh_tao_yeu_cau('Return', 'a1007', 'Wrong item', 'Khách báo giao sai mẫu', '[{"line_no":1,"qty":1}]');                                            -- RQ-0006
  perform public.cskh_tao_yeu_cau('Cancellation', '77201', 'Ordered twice', 'Khách lỡ đặt 2 lần', '[]');                                                            -- RQ-0007

  perform public.cskh_duyet('RQ-0003', null);
  perform public.cskh_ghi_van_don('RQ-0003', 'GHN', 'GHN8823441');
  perform public.cskh_duyet('RQ-0004', null);
  perform public.cskh_ghi_van_don('RQ-0004', 'GHTK', 'GHTK5502198');
  perform public.cskh_duyet('RQ-0005', 'Ảnh khách gửi cho thấy nhãn size L');
  perform public.cskh_ghi_van_don('RQ-0005', 'Viettel Post', 'VTP7730015');
  perform public.cskh_tu_choi('RQ-0006', 'Ảnh đối chiếu cho thấy đúng mẫu khách đã đặt; khách nhầm mã sản phẩm.');

  -- Kho nhận và kiểm định
  perform public._rma_seed_as('kho@example.com');
  perform public.kho_ghi_nhan('RQ-0004', '[{"line_no":1,"received_qty":1,"result":"Damaged","disposition":"Quarantine","note":"Rách đường may vai trái"},
                                          {"line_no":2,"received_qty":1,"result":"Intact","disposition":"Restock","note":"Còn tem mác"}]');
  perform public.kho_chot('RQ-0004', '[{"line_no":1,"accepted_qty":1},{"line_no":2,"accepted_qty":1}]');
  perform public.kho_ghi_nhan('RQ-0005', '[{"line_no":1,"received_qty":1,"result":"Intact","disposition":"Restock","note":"Đúng size L shop giao nhầm"}]');
  perform public.kho_chot('RQ-0005', '[{"line_no":1,"accepted_qty":1}]');

  -- Kế toán hoàn tiền RQ-0005
  perform public._rma_seed_as('ketoan@example.com');
  perform public.kt_lap_phieu('RQ-0005', 590000, '1 × 590.000 đ theo kiểm định, không hoàn phí vận chuyển');
  perform public.kt_xac_nhan('RQ-0005', 'VCB-FT26352001');

  -- CSKH đóng hồ sơ RQ-0005
  perform public._rma_seed_as('cskh@example.com');
  perform public.cskh_dong_ho_so('RQ-0005');

  perform set_config('request.jwt.claims', '', true);
end $$;

drop function public._rma_seed_as(text);

notify pgrst, 'reload schema';

select 'Đã cài xong RMA: ' || (select count(*) from public.rma_request) || ' yêu cầu mẫu, '
       || (select count(*) from public.chatbot_draft) || ' bản nháp, '
       || (select count(*) from auth.users where email in ('cskh@example.com','kho@example.com','ketoan@example.com','admin@example.com')) || '/4 tài khoản đăng nhập.' as ket_qua;
