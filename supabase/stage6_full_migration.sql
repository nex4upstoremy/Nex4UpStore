-- =====================================================================
-- NEX4UP Stage 6: Supabase-Primary Operational Migration
--   - Phase 2: Fast Compressed Receipt Submission + Auto-Purging Buffer
--   - Phase 3: Atomic Admin Payment Approval / Rejection (Zero Reset Bug)
--   - Phase 4: Supabase-Primary Orders & Non-Downgrading Sheet Backfills
-- Safe to run on top of Stages 1-5 (`sgmyphflffpeqjmivfwq.supabase.co`).
-- Storage Policy:
--   Compressed receipt images are kept temporarily in `nex4up_temp_receipts`
--   for instant verification and AUTOMATICALLY purged once archived to
--   Google Drive (`nex4up_s6_service_promote_receipt_to_drive`) or expired.
-- =====================================================================

-- 1. Temporary Compressed Receipt Buffer (strict RLS — NO direct table access)
create table if not exists public.nex4up_temp_receipts (
  order_id text primary key,
  customer_email text not null default '',
  receipt_number text not null default '',
  payment_method text not null default '',
  mime_type text not null default 'image/jpeg',
  temp_data_url text,
  drive_url text not null default '',
  archived_to_drive boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists idx_nex4up_temp_receipts_cleanup
  on public.nex4up_temp_receipts (archived_to_drive, updated_at)
  where temp_data_url is not null;

alter table public.nex4up_temp_receipts enable row level security;
revoke all on public.nex4up_temp_receipts from anon, authenticated;

-- 2. Internal Helpers: Order Status Monotonic Rank & Receipt Space Cleanup
create or replace function public._nex4up_s6_status_rank(
  p_pay text,
  p_ful text default '',
  p_has_receipt boolean default false
)
returns int
language sql
immutable
as $$
  select case
    when lower(trim(coalesce(p_pay, ''))) in ('cancelled', 'refunded') then 100
    when lower(trim(coalesce(p_ful, ''))) in ('delivered', 'completed') then 60
    when lower(trim(coalesce(p_pay, ''))) = 'delivered' then 60
    when lower(trim(coalesce(p_ful, ''))) = 'shipped' then 50
    when lower(trim(coalesce(p_pay, ''))) = 'shipped' then 50
    when lower(trim(coalesce(p_pay, ''))) = 'paid' then 40
    when lower(trim(coalesce(p_pay, ''))) = 'awaiting verification' or coalesce(p_has_receipt, false) then 30
    when lower(trim(coalesce(p_pay, ''))) = 'pending' then 20
    else 10
  end;
$$;

create or replace function public._nex4up_s6_cleanup_temp_receipts()
returns int
language plpgsql
security definer
set search_path = public
as $$
declare
  v_purged int := 0;
begin
  update public.nex4up_temp_receipts t
  set temp_data_url = null,
      updated_at = now()
  where t.temp_data_url is not null
    and (
      t.archived_to_drive = true
      or t.created_at < now() - interval '7 days'
      or exists (
        select 1
        from public.nex4up_admin_orders a
        where upper(a.order_id) = upper(t.order_id)
          and lower(trim(coalesce(a.payment_status, ''))) in ('paid', 'cancelled', 'refunded', 'shipped', 'delivered')
          and a.updated_at < now() - interval '48 hours'
      )
    );

  get diagnostics v_purged = row_count;

  delete from public.nex4up_temp_receipts
  where temp_data_url is null
    and updated_at < now() - interval '30 days';

  return v_purged;
end;
$$;

-- 3. Customer Pre-Registration RPC (~100 ms at Checkout before GAS writes Sheet)
create or replace function public.nex4up_s6_register_pending_order(
  p_order jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_oid text := upper(trim(coalesce(p_order->>'order_id', '')));
  v_email text := lower(trim(coalesce(p_order->>'customer_email', '')));
  v_cname text := left(trim(coalesce(p_order->>'customer_name', '')), 120);
  v_phone text := left(trim(coalesce(p_order->>'phone', '')), 40);
  v_pm text := left(coalesce(nullif(trim(coalesce(p_order->>'payment_method', '')), ''), 'MAE'), 80);
  v_mkey text := left(coalesce(nullif(trim(coalesce(p_order->>'method_key', '')), ''), 'mae'), 40);
  v_items text := left(coalesce(p_order->>'items_summary', ''), 1000);
  v_total numeric(10,2) := greatest(0, coalesce(nullif(trim(coalesce(p_order->>'total_rm', '')), '')::numeric, 0));
  v_date_str text := to_char(now() at time zone 'Asia/Kuala_Lumpur', 'YYYY-MM-DD HH24:MI:SS');
  v_token text := '';
  v_pub_payload jsonb;
  v_adm_payload jsonb;
begin
  if v_oid = '' or v_oid !~ '^ORD-[0-9]{8}-[A-Z0-9]{3,12}$' then
    return jsonb_build_object('ok', false, 'error', 'invalid_order_id');
  end if;

  if v_email <> '' then
    insert into public.nex4up_chat_threads (email, customer_name, is_registered)
    values (v_email, v_cname, true)
    on conflict (email) do update
    set customer_name = case
          when excluded.customer_name <> '' and public.nex4up_chat_threads.customer_name = ''
          then excluded.customer_name
          else public.nex4up_chat_threads.customer_name
        end,
        updated_at = now()
    returning chat_token into v_token;
  end if;

  v_pub_payload := jsonb_build_object(
    'Order ID', v_oid,
    'Date', v_date_str,
    'Customer Name', v_cname,
    'Email', v_email,
    'Items', v_items,
    'Total (RM)', v_total,
    'Payment Method', v_pm,
    'Payment Status', 'Awaiting Payment',
    'Fulfilment Status', '',
    'Receipt Number', '',
    'Receipt URL', '',
    '_customerStatus', 'Awaiting Payment',
    '_tab', 'To Pay'
  );

  v_adm_payload := v_pub_payload || jsonb_build_object(
    'Phone', v_phone
  );

  insert into public.nex4up_orders_live (
    order_id, customer_email, payment_status, fulfilment_status, customer_status,
    order_tab, total_rm, payment_method, method_key, items_summary, has_receipt,
    tracking_number, tracking_url, queue_position, order_payload, created_at, updated_at
  )
  values (
    v_oid, v_email, 'Awaiting Payment', '', 'Awaiting Payment',
    'To Pay', v_total, v_pm, v_mkey, v_items, false,
    '', '', null, v_pub_payload, now(), now()
  )
  on conflict (order_id) do nothing;

  insert into public.nex4up_admin_orders (
    order_id, customer_email, payment_status, fulfilment_status, payment_method,
    total_rm, has_receipt, order_payload, created_at, updated_at
  )
  values (
    v_oid, v_email, 'Awaiting Payment', '', v_pm,
    v_total, false, v_adm_payload, now(), now()
  )
  on conflict (order_id) do nothing;

  return jsonb_build_object(
    'ok', true,
    'orderId', v_oid,
    'chatToken', coalesce(v_token, '')
  );
end;
$$;

-- 4. Fast Customer Order Validation for Receipt Upload (~60 ms, checks live & admin mirrors)
create or replace function public.nex4up_s6_validate_order_for_receipt(
  p_order_id text,
  p_email text default ''
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_oid text := upper(trim(coalesce(p_order_id, '')));
  v_email text := lower(trim(coalesce(p_email, '')));
  v_live public.nex4up_orders_live%rowtype;
  v_adm public.nex4up_admin_orders%rowtype;
  v_pay text;
  v_ful text;
  v_status text;
  v_pm text;
  v_mkey text;
  v_amt numeric(10,2);
  v_items text;
  v_has_rec boolean;
  v_rec_num text;
begin
  if v_oid = '' or length(v_oid) < 4 then
    return jsonb_build_object('ok', false, 'found', false, 'success', false, 'message', 'Please enter a valid Order ID.');
  end if;

  select * into v_live
  from public.nex4up_orders_live
  where upper(order_id) = v_oid
  limit 1;

  select * into v_adm
  from public.nex4up_admin_orders
  where upper(order_id) = v_oid
  limit 1;

  if v_live.order_id is null and v_adm.order_id is null then
    return jsonb_build_object('ok', true, 'found', false, 'success', false, 'message', 'Order ID not found: ' || v_oid);
  end if;

  -- If customer supplied an email and the stored email differs, require matching email
  if v_email <> '' then
    if coalesce(nullif(v_live.customer_email, ''), v_adm.customer_email, '') <> ''
       and lower(trim(coalesce(nullif(v_live.customer_email, ''), v_adm.customer_email, ''))) <> v_email then
      return jsonb_build_object('ok', true, 'found', false, 'success', false, 'message', 'That Order ID does not match the signed-in email.');
    end if;
  end if;

  v_pay := coalesce(nullif(v_adm.payment_status, ''), v_live.payment_status, 'Awaiting Payment');
  v_ful := coalesce(nullif(v_adm.fulfilment_status, ''), v_live.fulfilment_status, '');
  v_pm := coalesce(nullif(v_adm.payment_method, ''), nullif(v_live.payment_method, ''), 'MAE');
  v_mkey := coalesce(
    nullif(v_live.method_key, ''),
    case
      when lower(v_pm) like '%sociabuzz%' then 'sociabuzz'
      when lower(v_pm) like '%touch%' or lower(v_pm) like '%tng%' then 'tng'
      when lower(v_pm) like '%shopee%' then 'shopee'
      else 'mae'
    end
  );
  v_amt := coalesce(v_adm.total_rm, v_live.total_rm, 0);
  v_items := coalesce(nullif(v_live.items_summary, ''), v_adm.order_payload->>'Items', '');
  v_has_rec := coalesce(v_adm.has_receipt, v_live.has_receipt, false);
  v_rec_num := coalesce(nullif(v_adm.order_payload->>'Receipt Number', ''), v_live.order_payload->>'Receipt Number', '');

  if lower(trim(v_ful)) in ('shipped', 'delivered', 'completed') then
    v_status := 'Shipped';
  elsif lower(trim(v_pay)) = 'paid' then
    v_status := 'Paid';
  elsif lower(trim(v_pay)) in ('cancelled', 'refunded') then
    v_status := initcap(lower(trim(v_pay)));
  elsif v_has_rec or lower(trim(v_pay)) = 'awaiting verification' then
    v_status := 'Awaiting Verification';
  else
    v_status := v_pay;
  end if;

  return jsonb_build_object(
    'ok', true,
    'found', true,
    'success', true,
    'orderId', coalesce(v_adm.order_id, v_live.order_id),
    'amount', v_amt,
    'paymentMethod', v_pm,
    'methodKey', v_mkey,
    'status', v_status,
    'paymentStatus', v_pay,
    'fulfilmentStatus', v_ful,
    'items', v_items,
    'hasReceipt', v_has_rec,
    'receiptNumber', v_rec_num,
    'updatedAt', coalesce(v_adm.updated_at, v_live.updated_at)
  );
end;
$$;

-- 5. Fast Customer Receipt Upload RPC (stores compressed preview temporarily; Drive archives in background)
create or replace function public.nex4up_s6_submit_payment_receipt(
  p_order_id text,
  p_email text default '',
  p_receipt_number text default '',
  p_temp_data_url text default '',
  p_payment_method text default ''
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_oid text := upper(trim(coalesce(p_order_id, '')));
  v_email text := lower(trim(coalesce(p_email, '')));
  v_rec_num text := upper(left(trim(coalesce(p_receipt_number, '')), 64));
  v_img_url text := trim(coalesce(p_temp_data_url, ''));
  v_pm_in text := left(trim(coalesce(p_payment_method, '')), 80);
  v_adm public.nex4up_admin_orders%rowtype;
  v_live public.nex4up_orders_live%rowtype;
  v_cur_pay text;
  v_cur_ful text;
  v_cur_email text;
  v_cur_pm text;
  v_cur_mkey text;
  v_ch_key text;
  v_cust_token text := '';
  v_new_live_payload jsonb;
  v_new_adm_payload jsonb;
  v_mime text := 'image/jpeg';
  v_is_drive boolean := false;
begin
  if v_oid = '' or length(v_oid) < 4 then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_order_id', 'message', 'Invalid Order ID.');
  end if;

  if v_img_url = '' then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'missing_receipt', 'message', 'Please select a receipt image first.');
  end if;

  -- Strictly validate safe URL / compressed image Data URL and enforce compact size (<= 360 KB)
  if v_img_url ~* '^https://' then
    v_is_drive := true;
  elsif v_img_url ~* '^data:image/(jpeg|jpg|png|webp);base64,' then
    if length(v_img_url) > 360000 then
      return jsonb_build_object('ok', false, 'success', false, 'error', 'image_too_large', 'message', 'Compressed receipt exceeds 350 KB limit.');
    end if;
    if v_img_url ~* '^data:image/png;' then v_mime := 'image/png';
    elsif v_img_url ~* '^data:image/webp;' then v_mime := 'image/webp';
    else v_mime := 'image/jpeg';
    end if;
  else
    return jsonb_build_object('ok', false, 'success', false, 'error', 'unsupported_format', 'message', 'Use image receipt or Google Drive link.');
  end if;

  select * into v_adm
  from public.nex4up_admin_orders
  where upper(order_id) = v_oid
  for update;

  select * into v_live
  from public.nex4up_orders_live
  where upper(order_id) = v_oid
  for update;

  if v_adm.order_id is null and v_live.order_id is null then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'order_not_found', 'message', 'Order ID not found: ' || v_oid);
  end if;

  v_cur_email := lower(trim(coalesce(nullif(v_adm.customer_email, ''), v_live.customer_email, '')));
  if v_email <> '' and v_cur_email <> '' and v_cur_email <> v_email then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'email_mismatch', 'message', 'Order ID does not belong to this email address.');
  end if;

  v_cur_pay := coalesce(nullif(v_adm.payment_status, ''), v_live.payment_status, 'Awaiting Payment');
  v_cur_ful := coalesce(nullif(v_adm.fulfilment_status, ''), v_live.fulfilment_status, '');
  if lower(trim(v_cur_pay)) in ('paid', 'cancelled', 'refunded')
     or lower(trim(v_cur_ful)) in ('shipped', 'delivered', 'completed') then
    return jsonb_build_object(
      'ok', false,
      'success', false,
      'error', 'already_processed',
      'message', 'Order ' || v_oid || ' is already marked as ' || v_cur_pay || '.'
    );
  end if;

  if v_rec_num = '' then
    v_rec_num := 'RCT-' || to_char(now() at time zone 'Asia/Kuala_Lumpur', 'YYYYMMDD') || '-' ||
                 lpad(((floor(random() * 9000) + 1000)::int)::text, 4, '0');
  end if;

  v_cur_pm := coalesce(nullif(v_pm_in, ''), nullif(v_adm.payment_method, ''), nullif(v_live.payment_method, ''), 'MAE');
  v_cur_mkey := case
    when lower(v_cur_pm) like '%sociabuzz%' then 'sociabuzz'
    when lower(v_cur_pm) like '%touch%' or lower(v_cur_pm) like '%tng%' then 'tng'
    when lower(v_cur_pm) like '%shopee%' then 'shopee'
    else 'mae'
  end;

  insert into public.nex4up_temp_receipts (
    order_id, customer_email, receipt_number, payment_method, mime_type,
    temp_data_url, drive_url, archived_to_drive, created_at, updated_at
  )
  values (
    coalesce(v_adm.order_id, v_live.order_id, v_oid),
    coalesce(nullif(v_cur_email, ''), v_email),
    v_rec_num,
    v_cur_pm,
    v_mime,
    case when v_is_drive then null else v_img_url end,
    case when v_is_drive then v_img_url else '' end,
    v_is_drive,
    now(),
    now()
  )
  on conflict (order_id) do update
  set customer_email = excluded.customer_email,
      receipt_number = excluded.receipt_number,
      payment_method = excluded.payment_method,
      mime_type = excluded.mime_type,
      temp_data_url = excluded.temp_data_url,
      drive_url = case when excluded.drive_url <> '' then excluded.drive_url else public.nex4up_temp_receipts.drive_url end,
      archived_to_drive = excluded.archived_to_drive,
      updated_at = now();

  perform public._nex4up_s6_cleanup_temp_receipts();

  if v_live.order_id is not null then
    v_new_live_payload := coalesce(v_live.order_payload, '{}'::jsonb) || jsonb_build_object(
      'Payment Status', 'Awaiting Verification',
      'Payment Method', v_cur_pm,
      'Receipt Number', v_rec_num,
      'Receipt URL', v_img_url,
      '_customerStatus', 'Payment Verifying',
      '_tab', 'To Ship',
      '_receiptTempInSupabase', (not v_is_drive)
    );
    update public.nex4up_orders_live
    set payment_status = 'Awaiting Verification',
        payment_method = v_cur_pm,
        method_key = v_cur_mkey,
        customer_status = 'Payment Verifying',
        order_tab = 'To Ship',
        has_receipt = true,
        order_payload = v_new_live_payload,
        updated_at = now()
    where order_id = v_live.order_id;
  end if;

  if v_adm.order_id is not null then
    v_new_adm_payload := coalesce(v_adm.order_payload, '{}'::jsonb) || jsonb_build_object(
      'Payment Status', 'Awaiting Verification',
      'Payment Method', v_cur_pm,
      'Receipt Number', v_rec_num,
      'Receipt URL', v_img_url,
      '_customerStatus', 'Payment Verifying',
      '_tab', 'To Ship',
      '_receiptTempInSupabase', (not v_is_drive)
    );
    update public.nex4up_admin_orders
    set payment_status = 'Awaiting Verification',
        payment_method = v_cur_pm,
        has_receipt = true,
        order_payload = v_new_adm_payload,
        updated_at = now()
    where order_id = v_adm.order_id;
  elsif v_live.order_id is not null then
    v_new_adm_payload := v_new_live_payload;
    insert into public.nex4up_admin_orders (
      order_id, customer_email, payment_status, fulfilment_status, payment_method,
      total_rm, has_receipt, order_payload, created_at, updated_at
    )
    values (
      v_live.order_id, v_cur_email, 'Awaiting Verification', v_live.fulfilment_status, v_cur_pm,
      v_live.total_rm, true, v_new_adm_payload, v_live.created_at, now()
    )
    on conflict (order_id) do update
    set payment_status = 'Awaiting Verification',
        payment_method = excluded.payment_method,
        has_receipt = true,
        order_payload = excluded.order_payload,
        updated_at = now();
  end if;

  if v_cur_email <> '' then
    select coalesce(chat_token, '') into v_cust_token
    from public.nex4up_chat_threads
    where email = v_cur_email
    limit 1;
  end if;

  select config_val into v_ch_key
  from public.nex4up_admin_config
  where config_key = 'realtime_channel_key';

  return jsonb_build_object(
    'ok', true,
    'success', true,
    'orderId', coalesce(v_adm.order_id, v_live.order_id, v_oid),
    'receiptNumber', v_rec_num,
    'receiptUrl', v_img_url,
    'paymentStatus', 'Awaiting Verification',
    'paymentMethod', v_cur_pm,
    'chatToken', coalesce(v_cust_token, ''),
    'adminOrderPayload', coalesce(v_new_adm_payload, v_new_live_payload, '{}'::jsonb),
    'updatedAt', now()
  );
end;
$$;

-- 6. Fast Customer SociaBuzz Confirmation RPC (~80 ms)
create or replace function public.nex4up_s6_confirm_sociabuzz_fast(
  p_order_id text,
  p_email text default ''
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_oid text := upper(trim(coalesce(p_order_id, '')));
  v_rec_num text := 'SBZ-' || to_char(now() at time zone 'Asia/Kuala_Lumpur', 'YYYYMMDD') || '-' ||
                    lpad(((floor(random() * 9000) + 1000)::int)::text, 4, '0');
begin
  if v_oid = '' then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_order_id');
  end if;
  return public.nex4up_s6_submit_payment_receipt(
    v_oid,
    coalesce(p_email, ''),
    v_rec_num,
    'https://sociabuzz.com/nex4up/tribe#confirmed-' || v_oid,
    'SociaBuzz'
  );
end;
$$;

-- 7. Atomic Admin Order Status / Payment Approval / Rejection RPC (~100 ms)
create or replace function public.nex4up_s6_admin_update_order_status(
  p_admin_token text,
  p_order_id text,
  p_payment_status text default null,
  p_fulfilment_status text default null,
  p_rejection_reason text default null,
  p_tracking_number text default null,
  p_tracking_url text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_oid text := upper(trim(coalesce(p_order_id, '')));
  v_adm public.nex4up_admin_orders%rowtype;
  v_live public.nex4up_orders_live%rowtype;
  v_target_pay text;
  v_target_ful text;
  v_reason text := left(trim(coalesce(p_rejection_reason, '')), 500);
  v_trk_num text := nullif(left(trim(coalesce(p_tracking_number, '')), 120), '');
  v_trk_url text := nullif(left(trim(coalesce(p_tracking_url, '')), 500), '');
  v_has_rec boolean;
  v_cust_status text;
  v_order_tab text;
  v_adm_payload jsonb;
  v_live_payload jsonb;
  v_drive_url text := '';
  v_cust_token text := '';
  v_is_reject boolean := false;
  v_mut_ts bigint := (extract(epoch from now()) * 1000)::bigint;
begin
  if not public._nex4up_s4_is_valid_admin(p_admin_token) then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_admin_token', 'message', 'Admin session expired. Please refresh.');
  end if;

  if v_oid = '' then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_order_id', 'message', 'Missing Order ID.');
  end if;

  select * into v_adm
  from public.nex4up_admin_orders
  where upper(order_id) = v_oid
  for update;

  select * into v_live
  from public.nex4up_orders_live
  where upper(order_id) = v_oid
  for update;

  if v_adm.order_id is null and v_live.order_id is null then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'order_not_found', 'message', 'Order not found in Supabase: ' || v_oid);
  end if;

  -- Check if an archived Drive URL already exists in temp receipts table
  select coalesce(nullif(drive_url, ''), '') into v_drive_url
  from public.nex4up_temp_receipts
  where upper(order_id) = v_oid
  limit 1;

  v_adm_payload := coalesce(v_adm.order_payload, v_live.order_payload, '{}'::jsonb);
  v_live_payload := (coalesce(v_live.order_payload, v_adm.order_payload, '{}'::jsonb))
    - 'Cost (RM)' - 'Total Cost (RM)' - 'Profit' - 'Admin Notes' - 'Phone';

  if v_drive_url <> '' and coalesce(v_adm_payload->>'Receipt URL', '') like 'data:%' then
    v_adm_payload := jsonb_set(v_adm_payload, '{Receipt URL}', to_jsonb(v_drive_url));
    v_adm_payload := v_adm_payload - '_receiptTempInSupabase';
  end if;
  if v_drive_url <> '' and coalesce(v_live_payload->>'Receipt URL', '') like 'data:%' then
    v_live_payload := jsonb_set(v_live_payload, '{Receipt URL}', to_jsonb(v_drive_url));
    v_live_payload := v_live_payload - '_receiptTempInSupabase';
  end if;

  v_target_pay := coalesce(nullif(trim(coalesce(p_payment_status, '')), ''), nullif(v_adm.payment_status, ''), v_live.payment_status, 'Pending');
  v_target_ful := coalesce(nullif(trim(coalesce(p_fulfilment_status, '')), ''), nullif(v_adm.fulfilment_status, ''), v_live.fulfilment_status, '');
  v_has_rec := coalesce(v_adm.has_receipt, v_live.has_receipt, false);

  v_is_reject := (v_reason <> '') or (lower(trim(coalesce(p_payment_status, ''))) = 'awaiting payment');

  if v_is_reject and lower(trim(v_target_pay)) <> 'cancelled' then
    v_target_pay := 'Awaiting Payment';
    v_has_rec := false;
    v_cust_status := 'Awaiting Payment';
    v_order_tab := 'To Pay';
    v_adm_payload := v_adm_payload || jsonb_build_object(
      'Payment Status', 'Awaiting Payment',
      'Receipt Number', '',
      'Receipt URL', '',
      '_rejectionReason', v_reason,
      '_customerStatus', 'Awaiting Payment',
      '_tab', 'To Pay',
      '_sbConfirmedAt', v_mut_ts
    );
    v_live_payload := v_live_payload || jsonb_build_object(
      'Payment Status', 'Awaiting Payment',
      'Receipt Number', '',
      'Receipt URL', '',
      '_rejectionReason', v_reason,
      '_customerStatus', 'Awaiting Payment',
      '_tab', 'To Pay',
      '_sbConfirmedAt', v_mut_ts
    );
    update public.nex4up_temp_receipts
    set temp_data_url = null,
        updated_at = now()
    where upper(order_id) = v_oid;
  else
    -- Normalize tracking updates if supplied
    if v_trk_num is not null then
      v_adm_payload := jsonb_set(v_adm_payload, '{Tracking Number}', to_jsonb(v_trk_num));
      v_live_payload := jsonb_set(v_live_payload, '{Tracking Number}', to_jsonb(v_trk_num));
    end if;
    if v_trk_url is not null then
      v_adm_payload := jsonb_set(v_adm_payload, '{Tracking URL}', to_jsonb(v_trk_url));
      v_live_payload := jsonb_set(v_live_payload, '{Tracking URL}', to_jsonb(v_trk_url));
    end if;

    if lower(trim(v_target_pay)) in ('cancelled', 'refunded') then
      v_cust_status := initcap(lower(trim(v_target_pay)));
      v_order_tab := 'All';
    elsif lower(trim(v_target_ful)) in ('delivered', 'completed') then
      if lower(trim(v_target_pay)) in ('awaiting payment', 'awaiting verification', 'pending', '') then
        v_target_pay := 'Paid';
      end if;
      v_cust_status := 'Completed';
      v_order_tab := 'Completed';
    elsif lower(trim(v_target_ful)) = 'shipped' then
      if lower(trim(v_target_pay)) in ('awaiting payment', 'awaiting verification', 'pending', '') then
        v_target_pay := 'Paid';
      end if;
      v_cust_status := 'Shipped';
      v_order_tab := 'To Receive';
    elsif lower(trim(v_target_pay)) = 'paid' then
      v_cust_status := 'Paid — Awaiting Shipment';
      v_order_tab := 'To Ship';
    elsif lower(trim(v_target_pay)) = 'awaiting verification' or v_has_rec then
      v_target_pay := 'Awaiting Verification';
      v_cust_status := 'Payment Verifying';
      v_order_tab := 'To Ship';
    else
      v_cust_status := coalesce(nullif(v_target_pay, ''), 'Awaiting Payment');
      v_order_tab := 'To Pay';
    end if;

    v_adm_payload := v_adm_payload || jsonb_build_object(
      'Payment Status', v_target_pay,
      'Fulfilment Status', v_target_ful,
      '_customerStatus', v_cust_status,
      '_tab', v_order_tab,
      '_sbConfirmedAt', v_mut_ts
    );
    v_live_payload := v_live_payload || jsonb_build_object(
      'Payment Status', v_target_pay,
      'Fulfilment Status', v_target_ful,
      '_customerStatus', v_cust_status,
      '_tab', v_order_tab,
      '_sbConfirmedAt', v_mut_ts
    );

    if lower(trim(v_target_pay)) in ('paid', 'cancelled', 'refunded') and v_drive_url <> '' then
      update public.nex4up_temp_receipts
      set temp_data_url = null,
          archived_to_drive = true,
          updated_at = now()
      where upper(order_id) = v_oid;
    end if;
  end if;

  if v_adm.order_id is not null then
    update public.nex4up_admin_orders
    set payment_status = v_target_pay,
        fulfilment_status = v_target_ful,
        has_receipt = v_has_rec,
        order_payload = v_adm_payload,
        updated_at = now()
    where order_id = v_adm.order_id;
  end if;

  if v_live.order_id is not null then
    update public.nex4up_orders_live
    set payment_status = v_target_pay,
        fulfilment_status = v_target_ful,
        customer_status = v_cust_status,
        order_tab = v_order_tab,
        has_receipt = v_has_rec,
        tracking_number = coalesce(v_trk_num, tracking_number),
        tracking_url = coalesce(v_trk_url, tracking_url),
        order_payload = v_live_payload,
        updated_at = now()
    where order_id = v_live.order_id;
  end if;

  if coalesce(nullif(v_adm.customer_email, ''), v_live.customer_email, '') <> '' then
    select coalesce(chat_token, '') into v_cust_token
    from public.nex4up_chat_threads
    where email = lower(trim(coalesce(nullif(v_adm.customer_email, ''), v_live.customer_email, '')))
    limit 1;
  end if;

  return jsonb_build_object(
    'ok', true,
    'success', true,
    'orderId', coalesce(v_adm.order_id, v_live.order_id, v_oid),
    'paymentStatus', v_target_pay,
    'fulfilmentStatus', v_target_ful,
    'customerStatus', v_cust_status,
    'orderTab', v_order_tab,
    'hasReceipt', v_has_rec,
    'orderPayload', v_adm_payload,
    'liveOrderPayload', v_live_payload,
    'chatToken', coalesce(v_cust_token, ''),
    'confirmedAtMs', v_mut_ts,
    'updatedAt', now()
  );
end;
$$;

-- 8. Backend Service RPC (GAS -> Supabase): Promote Receipt to Permanent Google Drive URL & Free Temp Storage
create or replace function public.nex4up_s6_service_promote_receipt_to_drive(
  p_order_id text,
  p_drive_url text,
  p_receipt_number text default ''
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_oid text := upper(trim(coalesce(p_order_id, '')));
  v_drive_url text := left(trim(coalesce(p_drive_url, '')), 1000);
  v_rec_num text := upper(left(trim(coalesce(p_receipt_number, '')), 64));
  v_purged int := 0;
begin
  if v_oid = '' or v_drive_url = '' then
    return jsonb_build_object('ok', false, 'error', 'invalid_args');
  end if;

  update public.nex4up_temp_receipts
  set drive_url = v_drive_url,
      receipt_number = case when v_rec_num <> '' then v_rec_num else receipt_number end,
      archived_to_drive = true,
      temp_data_url = null,
      updated_at = now()
  where upper(order_id) = v_oid;

  update public.nex4up_admin_orders
  set has_receipt = true,
      order_payload = (
        order_payload
        || jsonb_build_object('Receipt URL', v_drive_url)
        || (case when v_rec_num <> '' then jsonb_build_object('Receipt Number', v_rec_num) else '{}'::jsonb end)
      ) - '_receiptTempInSupabase',
      updated_at = now()
  where upper(order_id) = v_oid;

  update public.nex4up_orders_live
  set has_receipt = true,
      order_payload = (
        order_payload
        || jsonb_build_object('Receipt URL', v_drive_url)
        || (case when v_rec_num <> '' then jsonb_build_object('Receipt Number', v_rec_num) else '{}'::jsonb end)
      ) - '_receiptTempInSupabase',
      updated_at = now()
  where upper(order_id) = v_oid;

  select public._nex4up_s6_cleanup_temp_receipts() into v_purged;

  return jsonb_build_object('ok', true, 'orderId', v_oid, 'driveUrl', v_drive_url, 'purgedTempRows', v_purged);
end;
$$;

-- 9. Harden Existing Stage 2/4 Upserts & Backfills Against Stale Sheet Downgrades + Guest Orders
create or replace function public.nex4up_s2_service_upsert_order(
  p_order jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_oid text := trim(coalesce(p_order->>'order_id', ''));
  v_email text := lower(trim(coalesce(p_order->>'customer_email', '')));
  v_token text := '';
  v_qpos int := nullif(trim(coalesce(p_order->>'queue_position', '')), '')::int;
  v_ts timestamptz := coalesce(nullif(trim(coalesce(p_order->>'created_at', '')), '')::timestamptz, now());
  v_inc_pay text := left(coalesce(p_order->>'payment_status', ''), 80);
  v_inc_ful text := left(coalesce(p_order->>'fulfilment_status', ''), 80);
  v_inc_rec boolean := coalesce((p_order->>'has_receipt')::boolean, false);
  v_inc_payload jsonb := coalesce(p_order->'order_payload', '{}'::jsonb);
  v_existing public.nex4up_orders_live%rowtype;
  v_keep_existing_status boolean := false;
begin
  if v_oid = '' then
    return jsonb_build_object('ok', false, 'error', 'missing_order_id');
  end if;

  if v_email <> '' then
    insert into public.nex4up_chat_threads (email, customer_name, is_registered)
    values (v_email, left(coalesce(p_order->>'customer_name', ''), 120), true)
    on conflict (email) do update
    set is_registered = true,
        updated_at = now()
    returning chat_token into v_token;
  end if;

  select * into v_existing
  from public.nex4up_orders_live
  where order_id = v_oid
  for update;

  if v_existing.order_id is not null then
    if public._nex4up_s6_status_rank(v_existing.payment_status, v_existing.fulfilment_status, v_existing.has_receipt)
       > public._nex4up_s6_status_rank(v_inc_pay, v_inc_ful, v_inc_rec)
       and v_existing.updated_at > now() - interval '15 minutes'
       and coalesce(v_inc_payload->>'_rejectionReason', '') = '' then
      v_keep_existing_status := true;
    end if;
  end if;

  if v_keep_existing_status then
    -- Preserve newer Supabase status while still accepting permanent Drive URL if incoming supplies one
    update public.nex4up_orders_live
    set order_payload = case
          when coalesce(v_inc_payload->>'Receipt URL', '') like 'https://%'
               and coalesce(public.nex4up_orders_live.order_payload->>'Receipt URL', '') like 'data:%'
          then (public.nex4up_orders_live.order_payload || jsonb_build_object('Receipt URL', v_inc_payload->>'Receipt URL')) - '_receiptTempInSupabase'
          else public.nex4up_orders_live.order_payload
        end,
        updated_at = now()
    where order_id = v_oid;

    return jsonb_build_object(
      'ok', true,
      'preserved_newer', true,
      'chat_token', coalesce(v_token, ''),
      'order_id', v_oid,
      'customer_status', v_existing.customer_status,
      'order_payload', v_existing.order_payload
    );
  end if;

  insert into public.nex4up_orders_live (
    order_id, customer_email, payment_status, fulfilment_status, customer_status,
    order_tab, total_rm, payment_method, method_key, items_summary, has_receipt,
    tracking_number, tracking_url, queue_position, order_payload, created_at, updated_at
  )
  values (
    v_oid,
    v_email,
    v_inc_pay,
    v_inc_ful,
    left(coalesce(p_order->>'customer_status', ''), 120),
    left(coalesce(p_order->>'order_tab', 'All'), 40),
    coalesce(nullif(trim(coalesce(p_order->>'total_rm', '')), '')::numeric, 0),
    left(coalesce(p_order->>'payment_method', ''), 80),
    left(coalesce(p_order->>'method_key', 'mae'), 40),
    left(coalesce(p_order->>'items_summary', ''), 1000),
    v_inc_rec,
    left(coalesce(p_order->>'tracking_number', ''), 120),
    left(coalesce(p_order->>'tracking_url', ''), 500),
    v_qpos,
    v_inc_payload,
    v_ts,
    now()
  )
  on conflict (order_id) do update
  set customer_email = case when excluded.customer_email <> '' then excluded.customer_email else public.nex4up_orders_live.customer_email end,
      payment_status = excluded.payment_status,
      fulfilment_status = excluded.fulfilment_status,
      customer_status = excluded.customer_status,
      order_tab = excluded.order_tab,
      total_rm = excluded.total_rm,
      payment_method = excluded.payment_method,
      method_key = excluded.method_key,
      items_summary = excluded.items_summary,
      has_receipt = excluded.has_receipt,
      tracking_number = excluded.tracking_number,
      tracking_url = excluded.tracking_url,
      queue_position = excluded.queue_position,
      order_payload = case
        when coalesce(excluded.order_payload->>'Receipt URL', '') = ''
             and coalesce(public.nex4up_orders_live.order_payload->>'Receipt URL', '') like 'data:%'
             and excluded.has_receipt = true
        then excluded.order_payload || jsonb_build_object('Receipt URL', public.nex4up_orders_live.order_payload->>'Receipt URL')
        else excluded.order_payload
      end,
      updated_at = now();

  return jsonb_build_object(
    'ok', true,
    'chat_token', coalesce(v_token, ''),
    'order_id', v_oid,
    'customer_status', left(coalesce(p_order->>'customer_status', ''), 120),
    'order_payload', v_inc_payload
  );
end;
$$;

create or replace function public.nex4up_s4_service_upsert_admin_order(
  p_order jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_oid text := trim(coalesce(p_order->>'order_id', ''));
  v_ch_key text;
  v_inc_pay text := coalesce(p_order->>'payment_status', '');
  v_inc_ful text := coalesce(p_order->>'fulfilment_status', '');
  v_inc_rec boolean := coalesce((p_order->>'has_receipt')::boolean, false);
  v_inc_payload jsonb := coalesce(p_order->'order_payload', '{}'::jsonb);
  v_inc_rec_url text := coalesce(v_inc_payload->>'Receipt URL', '');
  v_existing public.nex4up_admin_orders%rowtype;
  v_keep_newer boolean := false;
begin
  if v_oid = '' then
    return jsonb_build_object('ok', false, 'error', 'invalid_order_id');
  end if;

  if v_inc_rec_url like 'https://%' then
    update public.nex4up_temp_receipts
    set drive_url = left(v_inc_rec_url, 1000),
        archived_to_drive = true,
        temp_data_url = null,
        updated_at = now()
    where upper(order_id) = upper(v_oid)
      and temp_data_url is not null;
  end if;

  select * into v_existing
  from public.nex4up_admin_orders
  where order_id = v_oid
  for update;

  if v_existing.order_id is not null then
    if public._nex4up_s6_status_rank(v_existing.payment_status, v_existing.fulfilment_status, v_existing.has_receipt)
       > public._nex4up_s6_status_rank(v_inc_pay, v_inc_ful, v_inc_rec)
       and v_existing.updated_at > now() - interval '15 minutes'
       and coalesce(v_inc_payload->>'_rejectionReason', '') = '' then
      v_keep_newer := true;
    end if;
  end if;

  if v_keep_newer then
    if v_inc_rec_url like 'https://%' and coalesce(v_existing.order_payload->>'Receipt URL', '') like 'data:%' then
      update public.nex4up_admin_orders
      set order_payload = (public.nex4up_admin_orders.order_payload || jsonb_build_object('Receipt URL', v_inc_rec_url)) - '_receiptTempInSupabase',
          updated_at = now()
      where order_id = v_oid;
    end if;
  else
    insert into public.nex4up_admin_orders (
      order_id, customer_email, payment_status, fulfilment_status, payment_method,
      total_rm, has_receipt, order_payload, created_at, updated_at
    )
    values (
      v_oid,
      lower(trim(coalesce(p_order->>'customer_email', ''))),
      v_inc_pay,
      v_inc_ful,
      coalesce(p_order->>'payment_method', ''),
      coalesce((p_order->>'total_rm')::numeric, 0),
      v_inc_rec,
      v_inc_payload,
      coalesce(nullif(trim(coalesce(p_order->>'created_at', '')), '')::timestamptz, now()),
      now()
    )
    on conflict (order_id) do update
    set customer_email = case when excluded.customer_email <> '' then excluded.customer_email else public.nex4up_admin_orders.customer_email end,
        payment_status = excluded.payment_status,
        fulfilment_status = excluded.fulfilment_status,
        payment_method = excluded.payment_method,
        total_rm = excluded.total_rm,
        has_receipt = excluded.has_receipt,
        order_payload = case
          when coalesce(excluded.order_payload->>'Receipt URL', '') = ''
               and coalesce(public.nex4up_admin_orders.order_payload->>'Receipt URL', '') like 'data:%'
               and excluded.has_receipt = true
          then excluded.order_payload || jsonb_build_object('Receipt URL', public.nex4up_admin_orders.order_payload->>'Receipt URL')
          else excluded.order_payload
        end,
        updated_at = now();
  end if;

  select config_val into v_ch_key
  from public.nex4up_admin_config
  where config_key = 'realtime_channel_key';

  return jsonb_build_object('ok', true, 'order_id', v_oid, 'channel_key', coalesce(v_ch_key, ''));
end;
$$;

create or replace function public.nex4up_s4_service_backfill_admin_orders(
  p_orders jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_item jsonb;
  v_oid text;
  v_count int := 0;
  v_inc_pay text;
  v_inc_ful text;
  v_inc_rec boolean;
  v_inc_payload jsonb;
  v_existing public.nex4up_admin_orders%rowtype;
begin
  if p_orders is null or jsonb_typeof(p_orders) <> 'array' then
    return jsonb_build_object('ok', true, 'synced', 0);
  end if;

  for v_item in select * from jsonb_array_elements(p_orders) loop
    v_oid := trim(coalesce(v_item->>'order_id', ''));
    if v_oid = '' then continue; end if;

    v_inc_pay := coalesce(v_item->>'payment_status', '');
    v_inc_ful := coalesce(v_item->>'fulfilment_status', '');
    v_inc_rec := coalesce((v_item->>'has_receipt')::boolean, false);
    v_inc_payload := coalesce(v_item->'order_payload', '{}'::jsonb);

    select * into v_existing from public.nex4up_admin_orders where order_id = v_oid;

    -- Backfill must NEVER downgrade an order that already reached Paid/Shipped/Delivered/Cancelled
    -- or was freshly updated in Supabase within the last 15 minutes
    if v_existing.order_id is not null and
       public._nex4up_s6_status_rank(v_existing.payment_status, v_existing.fulfilment_status, v_existing.has_receipt)
       > public._nex4up_s6_status_rank(v_inc_pay, v_inc_ful, v_inc_rec) and (
         public._nex4up_s6_status_rank(v_existing.payment_status, v_existing.fulfilment_status, v_existing.has_receipt) >= 40
         or v_existing.updated_at > now() - interval '15 minutes'
       ) then
      if coalesce(v_inc_payload->>'Receipt URL', '') like 'https://%'
         and coalesce(v_existing.order_payload->>'Receipt URL', '') like 'data:%' then
        update public.nex4up_admin_orders
        set order_payload = (public.nex4up_admin_orders.order_payload || jsonb_build_object('Receipt URL', v_inc_payload->>'Receipt URL')) - '_receiptTempInSupabase',
            updated_at = now()
        where order_id = v_oid;
      end if;
      v_count := v_count + 1;
      continue;
    end if;

    insert into public.nex4up_admin_orders (
      order_id, customer_email, payment_status, fulfilment_status, payment_method,
      total_rm, has_receipt, order_payload, created_at, updated_at
    )
    values (
      v_oid,
      lower(trim(coalesce(v_item->>'customer_email', ''))),
      v_inc_pay,
      v_inc_ful,
      coalesce(v_item->>'payment_method', ''),
      coalesce((v_item->>'total_rm')::numeric, 0),
      v_inc_rec,
      v_inc_payload,
      coalesce(nullif(trim(coalesce(v_item->>'created_at', '')), '')::timestamptz, now()),
      now()
    )
    on conflict (order_id) do update
    set customer_email = case when excluded.customer_email <> '' then excluded.customer_email else public.nex4up_admin_orders.customer_email end,
        payment_status = excluded.payment_status,
        fulfilment_status = excluded.fulfilment_status,
        payment_method = excluded.payment_method,
        total_rm = excluded.total_rm,
        has_receipt = excluded.has_receipt,
        order_payload = case
          when coalesce(excluded.order_payload->>'Receipt URL', '') = ''
               and coalesce(public.nex4up_admin_orders.order_payload->>'Receipt URL', '') like 'data:%'
               and excluded.has_receipt = true
          then excluded.order_payload || jsonb_build_object('Receipt URL', public.nex4up_admin_orders.order_payload->>'Receipt URL')
          else excluded.order_payload
        end,
        updated_at = now();

    v_count := v_count + 1;
  end loop;

  perform public._nex4up_s6_cleanup_temp_receipts();

  return jsonb_build_object('ok', true, 'synced', v_count);
end;
$$;

-- 10. Strict Function Permissions
revoke all on function public._nex4up_s6_status_rank(text, text, boolean) from public;
revoke all on function public._nex4up_s6_cleanup_temp_receipts() from public, anon, authenticated;
grant execute on function public._nex4up_s6_cleanup_temp_receipts() to service_role;

revoke all on function public.nex4up_s6_register_pending_order(jsonb) from public;
revoke all on function public.nex4up_s6_validate_order_for_receipt(text, text) from public;
revoke all on function public.nex4up_s6_submit_payment_receipt(text, text, text, text, text) from public;
revoke all on function public.nex4up_s6_confirm_sociabuzz_fast(text, text) from public;
revoke all on function public.nex4up_s6_admin_update_order_status(text, text, text, text, text, text, text) from public;

grant execute on function public.nex4up_s6_register_pending_order(jsonb) to anon, authenticated, service_role;
grant execute on function public.nex4up_s6_validate_order_for_receipt(text, text) to anon, authenticated, service_role;
grant execute on function public.nex4up_s6_submit_payment_receipt(text, text, text, text, text) to anon, authenticated, service_role;
grant execute on function public.nex4up_s6_confirm_sociabuzz_fast(text, text) to anon, authenticated, service_role;
grant execute on function public.nex4up_s6_admin_update_order_status(text, text, text, text, text, text, text) to anon, authenticated, service_role;

revoke all on function public.nex4up_s6_service_promote_receipt_to_drive(text, text, text) from public, anon, authenticated;
grant execute on function public.nex4up_s6_service_promote_receipt_to_drive(text, text, text) to service_role;

notify pgrst, 'reload schema';
