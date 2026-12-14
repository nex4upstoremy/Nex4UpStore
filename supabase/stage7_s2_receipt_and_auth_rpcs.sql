-- =============================================================================
-- NEX4UP Stage 2 Phase 2 + Priority Customer Receipt Upload Hardening
-- Target Project: sgmyphflffpeqjmivfwq (Production)
-- Date: 2026-12-14
-- Notes:
--   1. Idempotent reconciliation of orphaned receipts in nex4up_temp_receipts
--   2. Permanent non-downgrade guards for order backfills & upserts
--   3. Receipt upload PDF/mobile image support (<= 1.5M chars), auto-create
--      missing ORD-... rows from fallback metadata, remove false email_mismatch
--   4. Stage 2 Phase 2 Customer Auth (sha256_gas_keyed -> bcrypt in-place upgrade)
--      & Profile/Gamer/Gaming Accounts/Frame/Privacy RPCs
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 1. One-Time Orphaned Receipt Reconciliation
-- -----------------------------------------------------------------------------
do $reconcile_receipts$
declare
  r record;
  v_url text;
  v_num text;
  v_adm public.nex4up_admin_orders%rowtype;
  v_live public.nex4up_orders_live%rowtype;
  v_cur_url text;
  v_cur_num text;
  v_cur_pay text;
  v_cur_ful text;
  v_needs_status boolean;
  v_patch jsonb;
begin
  for r in
    select
      order_id,
      customer_email,
      receipt_number,
      payment_method,
      temp_data_url,
      drive_url,
      archived_to_drive,
      updated_at
    from public.nex4up_temp_receipts
    where coalesce(nullif(trim(drive_url), ''), nullif(trim(temp_data_url), ''), '') <> ''
       or coalesce(trim(receipt_number), '') <> ''
  loop
    v_url := coalesce(nullif(trim(r.drive_url), ''), nullif(trim(r.temp_data_url), ''), '');
    v_num := coalesce(nullif(trim(r.receipt_number), ''), '');

    -- Reconcile nex4up_admin_orders
    select * into v_adm
    from public.nex4up_admin_orders
    where upper(order_id) = upper(r.order_id)
    for update;

    if v_adm.order_id is not null then
      v_cur_url := coalesce(v_adm.order_payload->>'Receipt URL', '');
      v_cur_num := coalesce(v_adm.order_payload->>'Receipt Number', '');
      v_cur_pay := coalesce(v_adm.payment_status, '');
      v_cur_ful := coalesce(v_adm.fulfilment_status, '');
      v_needs_status := lower(trim(v_cur_pay)) in ('', 'awaiting payment', 'pending')
                        and lower(trim(v_cur_ful)) not in ('shipped', 'delivered', 'completed')
                        and coalesce(v_adm.order_payload->>'_rejectionReason', '') = ''
                        and v_url <> '';

      if not v_adm.has_receipt
         or (v_cur_url = '' and v_url <> '')
         or (v_cur_url like 'data:%' and v_url like 'https://%')
         or (v_cur_num = '' and v_num <> '')
         or v_needs_status then
        v_patch := '{}'::jsonb;
        if (v_cur_url = '' and v_url <> '') or (v_cur_url like 'data:%' and v_url like 'https://%') then
          v_patch := v_patch || jsonb_build_object('Receipt URL', v_url);
        end if;
        if v_cur_num = '' and v_num <> '' then
          v_patch := v_patch || jsonb_build_object('Receipt Number', v_num);
        end if;
        if coalesce(r.payment_method, '') <> '' and coalesce(v_adm.payment_method, '') = '' then
          v_patch := v_patch || jsonb_build_object('Payment Method', r.payment_method);
        end if;
        if v_needs_status then
          v_patch := v_patch || jsonb_build_object(
            'Payment Status', 'Awaiting Verification',
            '_customerStatus', 'Payment Verifying',
            '_tab', 'To Ship'
          );
        end if;

        update public.nex4up_admin_orders
        set has_receipt = true,
            payment_status = case when v_needs_status then 'Awaiting Verification' else payment_status end,
            payment_method = case when coalesce(payment_method, '') = '' and coalesce(r.payment_method, '') <> '' then r.payment_method else payment_method end,
            order_payload = case
              when (coalesce(v_patch->>'Receipt URL', v_cur_url) like 'https://%')
              then (coalesce(order_payload, '{}'::jsonb) || v_patch) - '_receiptTempInSupabase'
              else coalesce(order_payload, '{}'::jsonb) || v_patch
            end,
            updated_at = greatest(updated_at, r.updated_at, now())
        where order_id = v_adm.order_id;
      end if;
    end if;

    -- Reconcile nex4up_orders_live
    select * into v_live
    from public.nex4up_orders_live
    where upper(order_id) = upper(r.order_id)
    for update;

    if v_live.order_id is not null then
      v_cur_url := coalesce(v_live.order_payload->>'Receipt URL', '');
      v_cur_num := coalesce(v_live.order_payload->>'Receipt Number', '');
      v_cur_pay := coalesce(v_live.payment_status, '');
      v_cur_ful := coalesce(v_live.fulfilment_status, '');
      v_needs_status := lower(trim(v_cur_pay)) in ('', 'awaiting payment', 'pending')
                        and lower(trim(v_cur_ful)) not in ('shipped', 'delivered', 'completed')
                        and coalesce(v_live.order_payload->>'_rejectionReason', '') = ''
                        and v_url <> '';

      if not v_live.has_receipt
         or (v_cur_url = '' and v_url <> '')
         or (v_cur_url like 'data:%' and v_url like 'https://%')
         or (v_cur_num = '' and v_num <> '')
         or v_needs_status then
        v_patch := '{}'::jsonb;
        if (v_cur_url = '' and v_url <> '') or (v_cur_url like 'data:%' and v_url like 'https://%') then
          v_patch := v_patch || jsonb_build_object('Receipt URL', v_url);
        end if;
        if v_cur_num = '' and v_num <> '' then
          v_patch := v_patch || jsonb_build_object('Receipt Number', v_num);
        end if;
        if coalesce(r.payment_method, '') <> '' and coalesce(v_live.payment_method, '') = '' then
          v_patch := v_patch || jsonb_build_object('Payment Method', r.payment_method);
        end if;
        if v_needs_status then
          v_patch := v_patch || jsonb_build_object(
            'Payment Status', 'Awaiting Verification',
            '_customerStatus', 'Payment Verifying',
            '_tab', 'To Ship'
          );
        end if;

        update public.nex4up_orders_live
        set has_receipt = true,
            payment_status = case when v_needs_status then 'Awaiting Verification' else payment_status end,
            customer_status = case when v_needs_status then 'Payment Verifying' else customer_status end,
            order_tab = case when v_needs_status then 'To Ship' else order_tab end,
            payment_method = case when coalesce(payment_method, '') = '' and coalesce(r.payment_method, '') <> '' then r.payment_method else payment_method end,
            order_payload = case
              when (coalesce(v_patch->>'Receipt URL', v_cur_url) like 'https://%')
              then (coalesce(order_payload, '{}'::jsonb) || v_patch) - '_receiptTempInSupabase'
              else coalesce(order_payload, '{}'::jsonb) || v_patch
            end,
            updated_at = greatest(updated_at, r.updated_at, now())
        where order_id = v_live.order_id;
      end if;
    end if;
  end loop;
end
$reconcile_receipts$;

-- -----------------------------------------------------------------------------
-- 2. Safe Temp Receipt Cleanup (never purge unarchived Awaiting Verification receipts)
-- -----------------------------------------------------------------------------
create or replace function public._nex4up_s6_cleanup_temp_receipts()
returns int
language plpgsql
security definer
set search_path = public
as $fn$
declare
  v_purged int := 0;
begin
  update public.nex4up_temp_receipts t
  set temp_data_url = null,
      upload_status = case
        when t.archived_to_drive = true and coalesce(t.drive_url, '') like 'https://%' then 'archived'
        else t.upload_status
      end,
      updated_at = now()
  where t.temp_data_url is not null
    and (
      (t.archived_to_drive = true and coalesce(t.drive_url, '') like 'https://%')
      or exists (
        select 1
        from public.nex4up_admin_orders a
        where upper(a.order_id) = upper(t.order_id)
          and lower(trim(coalesce(a.payment_status, ''))) in ('paid', 'cancelled', 'refunded', 'shipped', 'delivered')
          and a.updated_at < now() - interval '14 days'
      )
    );

  get diagnostics v_purged = row_count;

  delete from public.nex4up_temp_receipts
  where temp_data_url is null
    and updated_at < now() - interval '30 days';

  return v_purged;
end;
$fn$;

-- -----------------------------------------------------------------------------
-- 3. Upgraded Receipt Order Lookup (removes false-positive email_mismatch)
-- -----------------------------------------------------------------------------
create or replace function public.nex4up_s6_validate_order_for_receipt(
  p_order_id text,
  p_email text default ''
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $fn$
declare
  v_oid text := upper(trim(coalesce(p_order_id, '')));
  v_live public.nex4up_orders_live%rowtype;
  v_adm public.nex4up_admin_orders%rowtype;
  v_tr public.nex4up_temp_receipts%rowtype;
  v_pay text;
  v_ful text;
  v_status text;
  v_pm text;
  v_mkey text;
  v_amt numeric(10,2);
  v_items text;
  v_tr_url text;
  v_rec_url text;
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

  select * into v_tr
  from public.nex4up_temp_receipts
  where upper(order_id) = v_oid
  limit 1;

  if v_live.order_id is null and v_adm.order_id is null and v_tr.order_id is null then
    return jsonb_build_object('ok', true, 'found', false, 'success', false, 'message', 'Order ID not found: ' || v_oid);
  end if;

  v_tr_url := coalesce(nullif(trim(v_tr.drive_url), ''), nullif(trim(v_tr.temp_data_url), ''), '');
  v_pay := coalesce(nullif(v_adm.payment_status, ''), nullif(v_live.payment_status, ''), case when v_tr.order_id is not null then 'Awaiting Verification' else 'Awaiting Payment' end);
  v_ful := coalesce(nullif(v_adm.fulfilment_status, ''), v_live.fulfilment_status, '');
  v_pm := coalesce(nullif(v_adm.payment_method, ''), nullif(v_live.payment_method, ''), nullif(v_tr.payment_method, ''), 'MAE');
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
  v_has_rec := coalesce(v_adm.has_receipt, false)
               or coalesce(v_live.has_receipt, false)
               or (v_tr_url <> '')
               or (coalesce(trim(v_tr.receipt_number), '') <> '');
  v_rec_num := coalesce(
    nullif(v_adm.order_payload->>'Receipt Number', ''),
    nullif(v_live.order_payload->>'Receipt Number', ''),
    nullif(trim(v_tr.receipt_number), ''),
    ''
  );
  v_rec_url := coalesce(
    case when coalesce(v_tr.drive_url, '') like 'https://%' then v_tr.drive_url else null end,
    nullif(v_adm.order_payload->>'Receipt URL', ''),
    nullif(v_live.order_payload->>'Receipt URL', ''),
    v_tr_url,
    ''
  );

  if lower(trim(v_ful)) in ('shipped', 'delivered', 'completed') then
    v_status := 'Shipped';
  elsif lower(trim(v_pay)) = 'paid' then
    v_status := 'Paid';
  elsif lower(trim(v_pay)) in ('cancelled', 'refunded') then
    v_status := initcap(lower(trim(v_pay)));
  elsif v_has_rec or lower(trim(v_pay)) = 'awaiting verification' then
    v_status := 'Awaiting Verification';
    if lower(trim(v_pay)) in ('', 'awaiting payment', 'pending') then
      v_pay := 'Awaiting Verification';
    end if;
  else
    v_status := v_pay;
  end if;

  return jsonb_build_object(
    'ok', true,
    'found', true,
    'success', true,
    'orderId', coalesce(v_adm.order_id, v_live.order_id, v_tr.order_id, v_oid),
    'amount', v_amt,
    'paymentMethod', v_pm,
    'methodKey', v_mkey,
    'status', v_status,
    'paymentStatus', v_pay,
    'fulfilmentStatus', v_ful,
    'items', v_items,
    'hasReceipt', v_has_rec,
    'receiptNumber', v_rec_num,
    'receiptUrl', v_rec_url,
    'updatedAt', coalesce(v_adm.updated_at, v_live.updated_at, v_tr.updated_at)
  );
end;
$fn$;

-- -----------------------------------------------------------------------------
-- 4. Upgraded Fast Customer Receipt Submit (Image + PDF <= 1.5M chars, auto-create ORD-...,
--    idempotency key, outbox enqueue, zero false email_mismatch)
-- -----------------------------------------------------------------------------
drop function if exists public.nex4up_s6_submit_payment_receipt(text, text, text, text, text);

create or replace function public.nex4up_s6_submit_payment_receipt(
  p_order_id text,
  p_email text default '',
  p_receipt_number text default '',
  p_temp_data_url text default '',
  p_payment_method text default '',
  p_idempotency_key text default null,
  p_fallback_amount numeric default null,
  p_fallback_items text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $fn$
declare
  v_oid text := upper(trim(coalesce(p_order_id, '')));
  v_email text := lower(trim(coalesce(p_email, '')));
  v_rec_num text := upper(left(trim(coalesce(p_receipt_number, '')), 64));
  v_img_url text := trim(coalesce(p_temp_data_url, ''));
  v_pm_in text := left(trim(coalesce(p_payment_method, '')), 80);
  v_idem text := nullif(left(trim(coalesce(p_idempotency_key, '')), 120), '');
  v_fb_amt numeric(10,2) := greatest(0, coalesce(p_fallback_amount, 0))::numeric(10,2);
  v_fb_items text := left(trim(coalesce(p_fallback_items, '')), 1000);
  v_adm public.nex4up_admin_orders%rowtype;
  v_live public.nex4up_orders_live%rowtype;
  v_tr public.nex4up_temp_receipts%rowtype;
  v_cur_pay text;
  v_cur_ful text;
  v_cur_email text;
  v_cur_pm text;
  v_cur_mkey text;
  v_cust_token text := '';
  v_new_live_payload jsonb;
  v_new_adm_payload jsonb;
  v_mime text := 'image/jpeg';
  v_is_drive boolean := false;
  v_b64_body text := '';
  v_bytes bigint := 0;
  v_out_oid text;
begin
  if v_oid = '' or length(v_oid) < 4 then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_order_id', 'message', 'Invalid Order ID.');
  end if;

  if v_img_url = '' then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'missing_receipt', 'message', 'Please select a receipt file first.');
  end if;

  if v_img_url ~* '^https://' then
    v_is_drive := true;
    v_mime := 'text/uri-list';
    v_bytes := length(v_img_url);
  elsif v_img_url ~* '^data:(image/(jpeg|jpg|png|webp|gif)|application/pdf);base64,' then
    if length(v_img_url) > 1500000 then
      return jsonb_build_object(
        'ok', false,
        'success', false,
        'error', 'image_too_large',
        'message', 'Receipt exceeds 1.1 MB fast-upload limit. Please choose a smaller image or PDF.'
      );
    end if;
    v_b64_body := regexp_replace(v_img_url, '^data:[^,]+,', '');
    if length(v_b64_body) < 16 then
      return jsonb_build_object('ok', false, 'success', false, 'error', 'corrupt_receipt', 'message', 'Receipt file appears empty. Please select the file again.');
    end if;
    v_bytes := floor(greatest(0, length(v_b64_body)) * 3.0 / 4.0)::bigint;
    if v_img_url ~* '^data:application/pdf;' then v_mime := 'application/pdf';
    elsif v_img_url ~* '^data:image/png;' then v_mime := 'image/png';
    elsif v_img_url ~* '^data:image/webp;' then v_mime := 'image/webp';
    elsif v_img_url ~* '^data:image/gif;' then v_mime := 'image/gif';
    else v_mime := 'image/jpeg';
    end if;
  else
    return jsonb_build_object('ok', false, 'success', false, 'error', 'unsupported_format', 'message', 'Use JPG/PNG/WEBP image, PDF receipt, or Google Drive link.');
  end if;

  if v_idem is not null and position(v_oid in upper(v_idem)) = 0 then
    v_idem := v_oid || ':' || v_idem;
  end if;

  select * into v_adm
  from public.nex4up_admin_orders
  where upper(order_id) = v_oid
  for update;

  select * into v_live
  from public.nex4up_orders_live
  where upper(order_id) = v_oid
  for update;

  select * into v_tr
  from public.nex4up_temp_receipts
  where upper(order_id) = v_oid
  limit 1;

  if v_adm.order_id is null and v_live.order_id is null then
    if v_oid ~ '^ORD-[0-9]{8}-[A-Z0-9]{3,12}$' then
      v_cur_pm := coalesce(nullif(v_pm_in, ''), 'MAE');
      v_cur_mkey := case
        when lower(v_cur_pm) like '%sociabuzz%' then 'sociabuzz'
        when lower(v_cur_pm) like '%touch%' or lower(v_cur_pm) like '%tng%' then 'tng'
        when lower(v_cur_pm) like '%shopee%' then 'shopee'
        else 'mae'
      end;

      insert into public.nex4up_orders_live (
        order_id, customer_email, payment_status, fulfilment_status, customer_status,
        order_tab, total_rm, payment_method, method_key, items_summary, has_receipt,
        order_payload, created_at, updated_at
      )
      values (
        v_oid,
        v_email,
        'Awaiting Payment',
        'Pending',
        'Pending Payment',
        'To Pay',
        v_fb_amt,
        v_cur_pm,
        v_cur_mkey,
        coalesce(nullif(v_fb_items, ''), 'Order ' || v_oid),
        false,
        jsonb_build_object(
          'Order ID', v_oid,
          'Customer Email', v_email,
          'Items', coalesce(nullif(v_fb_items, ''), 'Order ' || v_oid),
          'Total (RM)', v_fb_amt,
          'Payment Status', 'Awaiting Payment',
          'Fulfilment Status', 'Pending',
          'Payment Method', v_cur_pm,
          '_customerStatus', 'Pending Payment',
          '_tab', 'To Pay',
          '_autoRecoveredOnReceipt', true
        ),
        now(),
        now()
      )
      on conflict (order_id) do nothing;

      insert into public.nex4up_admin_orders (
        order_id, customer_email, payment_status, fulfilment_status, payment_method,
        total_rm, has_receipt, order_payload, created_at, updated_at
      )
      values (
        v_oid,
        v_email,
        'Awaiting Payment',
        'Pending',
        v_cur_pm,
        v_fb_amt,
        false,
        jsonb_build_object(
          'Order ID', v_oid,
          'Customer Email', v_email,
          'Items', coalesce(nullif(v_fb_items, ''), 'Order ' || v_oid),
          'Total (RM)', v_fb_amt,
          'Payment Status', 'Awaiting Payment',
          'Fulfilment Status', 'Pending',
          'Payment Method', v_cur_pm,
          '_customerStatus', 'Pending Payment',
          '_tab', 'To Pay',
          '_autoRecoveredOnReceipt', true
        ),
        now(),
        now()
      )
      on conflict (order_id) do nothing;

      select * into v_adm from public.nex4up_admin_orders where order_id = v_oid for update;
      select * into v_live from public.nex4up_orders_live where order_id = v_oid for update;
    else
      return jsonb_build_object('ok', false, 'success', false, 'error', 'order_not_found', 'message', 'Order ID not found: ' || v_oid);
    end if;
  end if;

  v_out_oid := coalesce(v_adm.order_id, v_live.order_id, v_oid);
  v_cur_email := lower(trim(coalesce(nullif(v_adm.customer_email, ''), nullif(v_live.customer_email, ''), v_email, '')));
  v_cur_pay := coalesce(nullif(v_adm.payment_status, ''), v_live.payment_status, 'Awaiting Payment');
  v_cur_ful := coalesce(nullif(v_adm.fulfilment_status, ''), v_live.fulfilment_status, '');

  if lower(trim(v_cur_pay)) in ('paid', 'cancelled', 'refunded')
     or lower(trim(v_cur_ful)) in ('shipped', 'delivered', 'completed') then
    return jsonb_build_object(
      'ok', false,
      'success', false,
      'error', 'already_processed',
      'message', 'Order ' || v_out_oid || ' is already marked as ' || v_cur_pay || '.'
    );
  end if;

  -- Preserve receipt number if exact idempotency_key was already processed earlier
  if v_rec_num = '' and v_idem is not null and v_tr.order_id is not null and v_tr.idempotency_key = v_idem then
    v_rec_num := upper(trim(coalesce(v_tr.receipt_number, '')));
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
    temp_data_url, drive_url, archived_to_drive,
    idempotency_key, file_size_bytes, detected_mime_type, magic_bytes_verified, upload_status,
    created_at, updated_at
  )
  values (
    v_out_oid,
    v_cur_email,
    v_rec_num,
    v_cur_pm,
    v_mime,
    case when v_is_drive then null else v_img_url end,
    case when v_is_drive then v_img_url else '' end,
    v_is_drive,
    v_idem,
    v_bytes,
    v_mime,
    true,
    case when v_is_drive then 'archived' else 'confirmed' end,
    now(),
    now()
  )
  on conflict (order_id) do update
  set customer_email = case when excluded.customer_email <> '' then excluded.customer_email else public.nex4up_temp_receipts.customer_email end,
      receipt_number = excluded.receipt_number,
      payment_method = excluded.payment_method,
      mime_type = excluded.mime_type,
      temp_data_url = case
        when excluded.archived_to_drive and coalesce(excluded.drive_url, '') like 'https://%' then null
        else excluded.temp_data_url
      end,
      drive_url = case when excluded.drive_url <> '' then excluded.drive_url else public.nex4up_temp_receipts.drive_url end,
      archived_to_drive = (public.nex4up_temp_receipts.archived_to_drive or excluded.archived_to_drive),
      idempotency_key = coalesce(excluded.idempotency_key, public.nex4up_temp_receipts.idempotency_key),
      file_size_bytes = excluded.file_size_bytes,
      detected_mime_type = excluded.detected_mime_type,
      magic_bytes_verified = true,
      upload_status = case
        when public.nex4up_temp_receipts.archived_to_drive or excluded.archived_to_drive then 'archived'
        else 'confirmed'
      end,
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
    set customer_email = case when coalesce(customer_email, '') = '' and v_cur_email <> '' then v_cur_email else customer_email end,
        payment_status = 'Awaiting Verification',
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
    set customer_email = case when coalesce(customer_email, '') = '' and v_cur_email <> '' then v_cur_email else customer_email end,
        payment_status = 'Awaiting Verification',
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
    set customer_email = case when coalesce(public.nex4up_admin_orders.customer_email, '') = '' and excluded.customer_email <> '' then excluded.customer_email else public.nex4up_admin_orders.customer_email end,
        payment_status = 'Awaiting Verification',
        payment_method = excluded.payment_method,
        has_receipt = true,
        order_payload = excluded.order_payload,
        updated_at = now();
  end if;

  -- Enqueue reliable Telegram notification outbox item (idempotent per orderId + receiptNumber)
  insert into public.nex4up_notification_outbox (
    event_type, channel, reference_id, idempotency_key, payload, status
  )
  values (
    'receipt_uploaded',
    'telegram',
    v_out_oid,
    'outbox:receipt:' || v_out_oid || ':' || v_rec_num,
    jsonb_build_object(
      'orderId', v_out_oid,
      'receiptNumber', v_rec_num,
      'customerEmail', v_cur_email,
      'paymentMethod', v_cur_pm,
      'mimeType', v_mime,
      'fileSizeBytes', v_bytes,
      'amount', coalesce(v_adm.total_rm, v_live.total_rm, v_fb_amt, 0),
      'hasInlineData', (not v_is_drive)
    ),
    'pending'
  )
  on conflict (idempotency_key) do nothing;

  if v_cur_email <> '' then
    select coalesce(chat_token, '') into v_cust_token
    from public.nex4up_chat_threads
    where email = v_cur_email
    limit 1;
  end if;

  return jsonb_build_object(
    'ok', true,
    'success', true,
    'orderId', v_out_oid,
    'receiptNumber', v_rec_num,
    'receiptUrl', v_img_url,
    'mimeType', v_mime,
    'paymentStatus', 'Awaiting Verification',
    'paymentMethod', v_cur_pm,
    'chatToken', coalesce(v_cust_token, ''),
    'adminOrderPayload', coalesce(v_new_adm_payload, v_new_live_payload, '{}'::jsonb),
    'updatedAt', now()
  );
end;
$fn$;

-- -----------------------------------------------------------------------------
-- 5. Permanent Non-Downgrade Protection + Auto-Merge nex4up_temp_receipts
-- -----------------------------------------------------------------------------
create or replace function public.nex4up_s2_service_upsert_order(
  p_order jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $fn$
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
  v_inc_rec_url text := coalesce(v_inc_payload->>'Receipt URL', '');
  v_existing public.nex4up_orders_live%rowtype;
  v_tr public.nex4up_temp_receipts%rowtype;
  v_tr_url text := '';
  v_existing_rank int := 0;
  v_inc_rank int := 0;
  v_keep_existing_status boolean := false;
  v_merged_payload jsonb;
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

  select * into v_tr
  from public.nex4up_temp_receipts
  where upper(order_id) = upper(v_oid)
  limit 1;

  v_tr_url := coalesce(nullif(trim(v_tr.drive_url), ''), nullif(trim(v_tr.temp_data_url), ''), '');
  if v_tr_url <> '' or coalesce(trim(v_tr.receipt_number), '') <> '' then
    if coalesce(v_inc_payload->>'Receipt URL', '') = '' and v_tr_url <> '' then
      v_inc_payload := v_inc_payload || jsonb_build_object('Receipt URL', v_tr_url);
    end if;
    if coalesce(v_inc_payload->>'Receipt Number', '') = '' and coalesce(trim(v_tr.receipt_number), '') <> '' then
      v_inc_payload := v_inc_payload || jsonb_build_object('Receipt Number', v_tr.receipt_number);
    end if;
    if coalesce(v_inc_payload->>'_rejectionReason', '') = '' then
      v_inc_rec := true;
      if lower(trim(v_inc_pay)) in ('', 'awaiting payment', 'pending') then
        v_inc_pay := 'Awaiting Verification';
        v_inc_payload := v_inc_payload || jsonb_build_object(
          'Payment Status', 'Awaiting Verification',
          '_customerStatus', 'Payment Verifying',
          '_tab', 'To Ship'
        );
      end if;
    end if;
  end if;

  select * into v_existing
  from public.nex4up_orders_live
  where order_id = v_oid
  for update;

  if v_existing.order_id is not null then
    v_existing_rank := public._nex4up_s6_status_rank(v_existing.payment_status, v_existing.fulfilment_status, v_existing.has_receipt);
    v_inc_rank := public._nex4up_s6_status_rank(v_inc_pay, v_inc_ful, v_inc_rec);
    if v_existing_rank > v_inc_rank
       and (v_existing_rank >= 30 or v_existing.has_receipt)
       and coalesce(v_inc_payload->>'_rejectionReason', '') = '' then
      v_keep_existing_status := true;
    end if;
  end if;

  if v_keep_existing_status then
    update public.nex4up_orders_live
    set order_payload = case
          when v_inc_rec_url like 'https://%'
               and coalesce(public.nex4up_orders_live.order_payload->>'Receipt URL', '') not like 'https://%'
          then (public.nex4up_orders_live.order_payload || jsonb_build_object('Receipt URL', v_inc_rec_url)) - '_receiptTempInSupabase'
          else public.nex4up_orders_live.order_payload
        end,
        updated_at = now()
    where order_id = v_oid
    returning order_payload into v_merged_payload;

    return jsonb_build_object(
      'ok', true,
      'preserved_newer', true,
      'chat_token', coalesce(v_token, ''),
      'order_id', v_oid,
      'customer_status', v_existing.customer_status,
      'order_payload', coalesce(v_merged_payload, v_existing.order_payload)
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
    left(coalesce(nullif(v_inc_payload->>'_customerStatus', ''), coalesce(p_order->>'customer_status', '')), 120),
    left(coalesce(nullif(v_inc_payload->>'_tab', ''), coalesce(p_order->>'order_tab', 'All')), 40),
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
      has_receipt = (excluded.has_receipt or (public.nex4up_orders_live.has_receipt and coalesce(excluded.order_payload->>'_rejectionReason', '') = '')),
      tracking_number = excluded.tracking_number,
      tracking_url = excluded.tracking_url,
      queue_position = excluded.queue_position,
      order_payload = case
        when coalesce(excluded.order_payload->>'Receipt URL', '') = ''
             and coalesce(public.nex4up_orders_live.order_payload->>'Receipt URL', '') <> ''
             and coalesce(excluded.order_payload->>'_rejectionReason', '') = ''
        then excluded.order_payload || jsonb_build_object(
          'Receipt URL', public.nex4up_orders_live.order_payload->>'Receipt URL',
          'Receipt Number', coalesce(nullif(excluded.order_payload->>'Receipt Number', ''), public.nex4up_orders_live.order_payload->>'Receipt Number', '')
        )
        else excluded.order_payload
      end,
      updated_at = now();

  return jsonb_build_object(
    'ok', true,
    'chat_token', coalesce(v_token, ''),
    'order_id', v_oid,
    'customer_status', left(coalesce(nullif(v_inc_payload->>'_customerStatus', ''), coalesce(p_order->>'customer_status', '')), 120),
    'order_payload', v_inc_payload
  );
end;
$fn$;

create or replace function public.nex4up_s2_service_backfill_orders(
  p_email text,
  p_orders jsonb default '[]'::jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $fn$
declare
  v_email text := lower(trim(coalesce(p_email, '')));
  v_item jsonb;
  v_count int := 0;
  v_oid text;
  v_inc_pay text;
  v_inc_ful text;
  v_inc_rec boolean;
  v_inc_payload jsonb;
  v_inc_rec_url text;
  v_existing public.nex4up_orders_live%rowtype;
  v_tr public.nex4up_temp_receipts%rowtype;
  v_tr_url text;
  v_existing_rank int;
  v_inc_rank int;
begin
  if v_email = '' then
    return jsonb_build_object('ok', false, 'error', 'invalid_email');
  end if;

  for v_item in select * from jsonb_array_elements(coalesce(p_orders, '[]'::jsonb))
  loop
    v_oid := trim(coalesce(v_item->>'order_id', ''));
    if v_oid = '' then continue; end if;

    v_inc_pay := left(coalesce(v_item->>'payment_status', ''), 80);
    v_inc_ful := left(coalesce(v_item->>'fulfilment_status', ''), 80);
    v_inc_rec := coalesce((v_item->>'has_receipt')::boolean, false);
    v_inc_payload := coalesce(v_item->'order_payload', '{}'::jsonb);
    v_inc_rec_url := coalesce(v_inc_payload->>'Receipt URL', '');

    select * into v_tr
    from public.nex4up_temp_receipts
    where upper(order_id) = upper(v_oid)
    limit 1;

    v_tr_url := coalesce(nullif(trim(v_tr.drive_url), ''), nullif(trim(v_tr.temp_data_url), ''), '');
    if v_tr_url <> '' or coalesce(trim(v_tr.receipt_number), '') <> '' then
      if coalesce(v_inc_payload->>'Receipt URL', '') = '' and v_tr_url <> '' then
        v_inc_payload := v_inc_payload || jsonb_build_object('Receipt URL', v_tr_url);
      end if;
      if coalesce(v_inc_payload->>'Receipt Number', '') = '' and coalesce(trim(v_tr.receipt_number), '') <> '' then
        v_inc_payload := v_inc_payload || jsonb_build_object('Receipt Number', v_tr.receipt_number);
      end if;
      if coalesce(v_inc_payload->>'_rejectionReason', '') = '' then
        v_inc_rec := true;
        if lower(trim(v_inc_pay)) in ('', 'awaiting payment', 'pending') then
          v_inc_pay := 'Awaiting Verification';
          v_inc_payload := v_inc_payload || jsonb_build_object(
            'Payment Status', 'Awaiting Verification',
            '_customerStatus', 'Payment Verifying',
            '_tab', 'To Ship'
          );
        end if;
      end if;
    end if;

    select * into v_existing
    from public.nex4up_orders_live
    where order_id = v_oid;

    if v_existing.order_id is not null then
      v_existing_rank := public._nex4up_s6_status_rank(v_existing.payment_status, v_existing.fulfilment_status, v_existing.has_receipt);
      v_inc_rank := public._nex4up_s6_status_rank(v_inc_pay, v_inc_ful, v_inc_rec);
      if v_existing_rank > v_inc_rank
         and (v_existing_rank >= 30 or v_existing.has_receipt)
         and coalesce(v_inc_payload->>'_rejectionReason', '') = '' then
        if v_inc_rec_url like 'https://%'
           and coalesce(v_existing.order_payload->>'Receipt URL', '') not like 'https://%' then
          update public.nex4up_orders_live
          set order_payload = (public.nex4up_orders_live.order_payload || jsonb_build_object('Receipt URL', v_inc_rec_url)) - '_receiptTempInSupabase',
              updated_at = now()
          where order_id = v_oid;
        end if;
        v_count := v_count + 1;
        continue;
      end if;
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
      left(coalesce(nullif(v_inc_payload->>'_customerStatus', ''), coalesce(v_item->>'customer_status', '')), 120),
      left(coalesce(nullif(v_inc_payload->>'_tab', ''), coalesce(v_item->>'order_tab', 'All')), 40),
      coalesce(nullif(trim(coalesce(v_item->>'total_rm', '')), '')::numeric, 0),
      left(coalesce(v_item->>'payment_method', ''), 80),
      left(coalesce(v_item->>'method_key', 'mae'), 40),
      left(coalesce(v_item->>'items_summary', ''), 1000),
      v_inc_rec,
      left(coalesce(v_item->>'tracking_number', ''), 120),
      left(coalesce(v_item->>'tracking_url', ''), 500),
      nullif(trim(coalesce(v_item->>'queue_position', '')), '')::int,
      v_inc_payload,
      coalesce(nullif(trim(coalesce(v_item->>'created_at', '')), '')::timestamptz, now()),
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
        has_receipt = (excluded.has_receipt or (public.nex4up_orders_live.has_receipt and coalesce(excluded.order_payload->>'_rejectionReason', '') = '')),
        tracking_number = excluded.tracking_number,
        tracking_url = excluded.tracking_url,
        queue_position = excluded.queue_position,
        order_payload = case
          when coalesce(excluded.order_payload->>'Receipt URL', '') = ''
               and coalesce(public.nex4up_orders_live.order_payload->>'Receipt URL', '') <> ''
               and coalesce(excluded.order_payload->>'_rejectionReason', '') = ''
          then excluded.order_payload || jsonb_build_object(
            'Receipt URL', public.nex4up_orders_live.order_payload->>'Receipt URL',
            'Receipt Number', coalesce(nullif(excluded.order_payload->>'Receipt Number', ''), public.nex4up_orders_live.order_payload->>'Receipt Number', '')
          )
          else excluded.order_payload
        end,
        updated_at = now();

    v_count := v_count + 1;
  end loop;

  return jsonb_build_object('ok', true, 'synced', v_count);
end;
$fn$;

create or replace function public.nex4up_s4_service_upsert_admin_order(
  p_order jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $fn$
declare
  v_oid text := trim(coalesce(p_order->>'order_id', ''));
  v_ch_key text;
  v_inc_pay text := coalesce(p_order->>'payment_status', '');
  v_inc_ful text := coalesce(p_order->>'fulfilment_status', '');
  v_inc_rec boolean := coalesce((p_order->>'has_receipt')::boolean, false);
  v_inc_payload jsonb := coalesce(p_order->'order_payload', '{}'::jsonb);
  v_inc_rec_url text := coalesce(v_inc_payload->>'Receipt URL', '');
  v_existing public.nex4up_admin_orders%rowtype;
  v_tr public.nex4up_temp_receipts%rowtype;
  v_tr_url text := '';
  v_existing_rank int := 0;
  v_inc_rank int := 0;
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
        upload_status = 'archived',
        updated_at = now()
    where upper(order_id) = upper(v_oid);
  end if;

  select * into v_tr
  from public.nex4up_temp_receipts
  where upper(order_id) = upper(v_oid)
  limit 1;

  v_tr_url := coalesce(nullif(trim(v_tr.drive_url), ''), nullif(trim(v_tr.temp_data_url), ''), '');
  if v_tr_url <> '' or coalesce(trim(v_tr.receipt_number), '') <> '' then
    if coalesce(v_inc_payload->>'Receipt URL', '') = '' and v_tr_url <> '' then
      v_inc_payload := v_inc_payload || jsonb_build_object('Receipt URL', v_tr_url);
      v_inc_rec_url := v_tr_url;
    end if;
    if coalesce(v_inc_payload->>'Receipt Number', '') = '' and coalesce(trim(v_tr.receipt_number), '') <> '' then
      v_inc_payload := v_inc_payload || jsonb_build_object('Receipt Number', v_tr.receipt_number);
    end if;
    if coalesce(v_inc_payload->>'_rejectionReason', '') = '' then
      v_inc_rec := true;
      if lower(trim(v_inc_pay)) in ('', 'awaiting payment', 'pending') then
        v_inc_pay := 'Awaiting Verification';
        v_inc_payload := v_inc_payload || jsonb_build_object(
          'Payment Status', 'Awaiting Verification',
          '_customerStatus', 'Payment Verifying',
          '_tab', 'To Ship'
        );
      end if;
    end if;
  end if;

  select * into v_existing
  from public.nex4up_admin_orders
  where order_id = v_oid
  for update;

  if v_existing.order_id is not null then
    v_existing_rank := public._nex4up_s6_status_rank(v_existing.payment_status, v_existing.fulfilment_status, v_existing.has_receipt);
    v_inc_rank := public._nex4up_s6_status_rank(v_inc_pay, v_inc_ful, v_inc_rec);
    if v_existing_rank > v_inc_rank
       and (v_existing_rank >= 30 or v_existing.has_receipt)
       and coalesce(v_inc_payload->>'_rejectionReason', '') = '' then
      v_keep_newer := true;
    end if;
  end if;

  if v_keep_newer then
    if v_inc_rec_url like 'https://%' and coalesce(v_existing.order_payload->>'Receipt URL', '') not like 'https://%' then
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
        has_receipt = (excluded.has_receipt or (public.nex4up_admin_orders.has_receipt and coalesce(excluded.order_payload->>'_rejectionReason', '') = '')),
        order_payload = case
          when coalesce(excluded.order_payload->>'Receipt URL', '') = ''
               and coalesce(public.nex4up_admin_orders.order_payload->>'Receipt URL', '') <> ''
               and coalesce(excluded.order_payload->>'_rejectionReason', '') = ''
          then excluded.order_payload || jsonb_build_object(
            'Receipt URL', public.nex4up_admin_orders.order_payload->>'Receipt URL',
            'Receipt Number', coalesce(nullif(excluded.order_payload->>'Receipt Number', ''), public.nex4up_admin_orders.order_payload->>'Receipt Number', '')
          )
          else excluded.order_payload
        end,
        updated_at = now();
  end if;

  select config_val into v_ch_key
  from public.nex4up_admin_config
  where config_key = 'realtime_channel_key';

  return jsonb_build_object('ok', true, 'order_id', v_oid, 'channel_key', coalesce(v_ch_key, ''));
end;
$fn$;

create or replace function public.nex4up_s4_service_backfill_admin_orders(
  p_orders jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $fn$
declare
  v_item jsonb;
  v_oid text;
  v_count int := 0;
  v_inc_pay text;
  v_inc_ful text;
  v_inc_rec boolean;
  v_inc_payload jsonb;
  v_inc_rec_url text;
  v_existing public.nex4up_admin_orders%rowtype;
  v_tr public.nex4up_temp_receipts%rowtype;
  v_tr_url text;
  v_existing_rank int;
  v_inc_rank int;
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
    v_inc_rec_url := coalesce(v_inc_payload->>'Receipt URL', '');

    if v_inc_rec_url like 'https://%' then
      update public.nex4up_temp_receipts
      set drive_url = left(v_inc_rec_url, 1000),
          archived_to_drive = true,
          temp_data_url = null,
          upload_status = 'archived',
          updated_at = now()
      where upper(order_id) = upper(v_oid);
    end if;

    select * into v_tr
    from public.nex4up_temp_receipts
    where upper(order_id) = upper(v_oid)
    limit 1;

    v_tr_url := coalesce(nullif(trim(v_tr.drive_url), ''), nullif(trim(v_tr.temp_data_url), ''), '');
    if v_tr_url <> '' or coalesce(trim(v_tr.receipt_number), '') <> '' then
      if coalesce(v_inc_payload->>'Receipt URL', '') = '' and v_tr_url <> '' then
        v_inc_payload := v_inc_payload || jsonb_build_object('Receipt URL', v_tr_url);
        v_inc_rec_url := v_tr_url;
      end if;
      if coalesce(v_inc_payload->>'Receipt Number', '') = '' and coalesce(trim(v_tr.receipt_number), '') <> '' then
        v_inc_payload := v_inc_payload || jsonb_build_object('Receipt Number', v_tr.receipt_number);
      end if;
      if coalesce(v_inc_payload->>'_rejectionReason', '') = '' then
        v_inc_rec := true;
        if lower(trim(v_inc_pay)) in ('', 'awaiting payment', 'pending') then
          v_inc_pay := 'Awaiting Verification';
          v_inc_payload := v_inc_payload || jsonb_build_object(
            'Payment Status', 'Awaiting Verification',
            '_customerStatus', 'Payment Verifying',
            '_tab', 'To Ship'
          );
        end if;
      end if;
    end if;

    select * into v_existing from public.nex4up_admin_orders where order_id = v_oid;

    -- Backfill must NEVER downgrade an order that has already received a receipt (rank >= 30)
    -- or progressed to Paid/Shipped/Delivered/Cancelled, regardless of age.
    if v_existing.order_id is not null then
      v_existing_rank := public._nex4up_s6_status_rank(v_existing.payment_status, v_existing.fulfilment_status, v_existing.has_receipt);
      v_inc_rank := public._nex4up_s6_status_rank(v_inc_pay, v_inc_ful, v_inc_rec);
      if v_existing_rank > v_inc_rank
         and (v_existing_rank >= 30 or v_existing.has_receipt)
         and coalesce(v_inc_payload->>'_rejectionReason', '') = '' then
        if v_inc_rec_url like 'https://%'
           and coalesce(v_existing.order_payload->>'Receipt URL', '') not like 'https://%' then
          update public.nex4up_admin_orders
          set order_payload = (public.nex4up_admin_orders.order_payload || jsonb_build_object('Receipt URL', v_inc_rec_url)) - '_receiptTempInSupabase',
              updated_at = now()
          where order_id = v_oid;
        end if;
        v_count := v_count + 1;
        continue;
      end if;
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
        has_receipt = (excluded.has_receipt or (public.nex4up_admin_orders.has_receipt and coalesce(excluded.order_payload->>'_rejectionReason', '') = '')),
        order_payload = case
          when coalesce(excluded.order_payload->>'Receipt URL', '') = ''
               and coalesce(public.nex4up_admin_orders.order_payload->>'Receipt URL', '') <> ''
               and coalesce(excluded.order_payload->>'_rejectionReason', '') = ''
          then excluded.order_payload || jsonb_build_object(
            'Receipt URL', public.nex4up_admin_orders.order_payload->>'Receipt URL',
            'Receipt Number', coalesce(nullif(excluded.order_payload->>'Receipt Number', ''), public.nex4up_admin_orders.order_payload->>'Receipt Number', '')
          )
          else excluded.order_payload
        end,
        updated_at = now();

    v_count := v_count + 1;
  end loop;

  perform public._nex4up_s6_cleanup_temp_receipts();

  return jsonb_build_object('ok', true, 'synced', v_count);
end;
$fn$;

-- Auto-merge nex4up_temp_receipts on reads so Customer My Orders & Admin Approval Queue always see uploaded receipts
create or replace function public.nex4up_s2_get_my_orders(
  p_email text,
  p_stream_token text,
  p_limit int default 100
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $fn$
declare
  v_email text := lower(trim(coalesce(p_email, '')));
  v_token text := trim(coalesce(p_stream_token, ''));
  v_lim int := greatest(1, least(coalesce(p_limit, 100), 200));
  v_orders jsonb;
begin
  if not exists (
    select 1 from public.nex4up_chat_threads
    where email = v_email and chat_token = v_token and is_registered = true
  ) then
    return jsonb_build_object('ok', false, 'error', 'invalid_token');
  end if;

  select coalesce(
    jsonb_agg(sub.merged_payload order by sub.created_at desc, sub.order_id desc),
    '[]'::jsonb
  )
  into v_orders
  from (
    select
      o.order_id,
      o.created_at,
      case
        when tr.order_id is null then o.order_payload
        else o.order_payload || jsonb_strip_nulls(jsonb_build_object(
          'Receipt URL', case
            when coalesce(o.order_payload->>'Receipt URL', '') like 'https://%' then null
            else nullif(coalesce(nullif(trim(tr.drive_url), ''), nullif(o.order_payload->>'Receipt URL', ''), nullif(trim(tr.temp_data_url), '')), '')
          end,
          'Receipt Number', case
            when coalesce(o.order_payload->>'Receipt Number', '') <> '' then null
            else nullif(trim(tr.receipt_number), '')
          end,
          'Payment Status', case
            when lower(trim(coalesce(o.payment_status, ''))) in ('', 'awaiting payment', 'pending')
                 and coalesce(o.order_payload->>'_rejectionReason', '') = ''
                 and coalesce(nullif(trim(tr.drive_url), ''), nullif(trim(tr.temp_data_url), ''), '') <> ''
            then 'Awaiting Verification'
            else null
          end,
          '_customerStatus', case
            when lower(trim(coalesce(o.payment_status, ''))) in ('', 'awaiting payment', 'pending')
                 and coalesce(o.order_payload->>'_rejectionReason', '') = ''
                 and coalesce(nullif(trim(tr.drive_url), ''), nullif(trim(tr.temp_data_url), ''), '') <> ''
            then 'Payment Verifying'
            else null
          end,
          '_tab', case
            when lower(trim(coalesce(o.payment_status, ''))) in ('', 'awaiting payment', 'pending')
                 and coalesce(o.order_payload->>'_rejectionReason', '') = ''
                 and coalesce(nullif(trim(tr.drive_url), ''), nullif(trim(tr.temp_data_url), ''), '') <> ''
            then 'To Ship'
            else null
          end
        ))
      end as merged_payload
    from public.nex4up_orders_live o
    left join public.nex4up_temp_receipts tr
      on upper(tr.order_id) = upper(o.order_id)
    where o.customer_email = v_email
    order by o.created_at desc, o.order_id desc
    limit v_lim
  ) sub;

  return jsonb_build_object('ok', true, 'orders', v_orders);
end;
$fn$;

create or replace function public.nex4up_s4_admin_get_orders(
  p_admin_token text,
  p_limit int default 500
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $fn$
declare
  v_lim int := greatest(1, least(coalesce(p_limit, 500), 1000));
  v_orders jsonb := '[]'::jsonb;
begin
  if not public._nex4up_s4_is_valid_admin(p_admin_token) then
    return jsonb_build_object('ok', false, 'error', 'invalid_admin_token');
  end if;

  select coalesce(
    jsonb_agg(sub.merged_payload order by sub.created_at desc, sub.order_id desc),
    '[]'::jsonb
  )
  into v_orders
  from (
    select
      o.order_id,
      o.created_at,
      case
        when tr.order_id is null then o.order_payload
        else o.order_payload || jsonb_strip_nulls(jsonb_build_object(
          'Receipt URL', case
            when coalesce(o.order_payload->>'Receipt URL', '') like 'https://%' then null
            else nullif(coalesce(nullif(trim(tr.drive_url), ''), nullif(o.order_payload->>'Receipt URL', ''), nullif(trim(tr.temp_data_url), '')), '')
          end,
          'Receipt Number', case
            when coalesce(o.order_payload->>'Receipt Number', '') <> '' then null
            else nullif(trim(tr.receipt_number), '')
          end,
          'Payment Status', case
            when lower(trim(coalesce(o.payment_status, ''))) in ('', 'awaiting payment', 'pending')
                 and coalesce(o.order_payload->>'_rejectionReason', '') = ''
                 and coalesce(nullif(trim(tr.drive_url), ''), nullif(trim(tr.temp_data_url), ''), '') <> ''
            then 'Awaiting Verification'
            else null
          end,
          '_customerStatus', case
            when lower(trim(coalesce(o.payment_status, ''))) in ('', 'awaiting payment', 'pending')
                 and coalesce(o.order_payload->>'_rejectionReason', '') = ''
                 and coalesce(nullif(trim(tr.drive_url), ''), nullif(trim(tr.temp_data_url), ''), '') <> ''
            then 'Payment Verifying'
            else null
          end,
          '_tab', case
            when lower(trim(coalesce(o.payment_status, ''))) in ('', 'awaiting payment', 'pending')
                 and coalesce(o.order_payload->>'_rejectionReason', '') = ''
                 and coalesce(nullif(trim(tr.drive_url), ''), nullif(trim(tr.temp_data_url), ''), '') <> ''
            then 'To Ship'
            else null
          end
        ))
      end as merged_payload
    from public.nex4up_admin_orders o
    left join public.nex4up_temp_receipts tr
      on upper(tr.order_id) = upper(o.order_id)
    order by o.created_at desc, o.order_id desc
    limit v_lim
  ) sub;

  return jsonb_build_object('ok', true, 'orders', v_orders);
end;
$fn$;

-- -----------------------------------------------------------------------------
-- 6. Stage 2 Phase 2 Private Rate Limiter & Customer Payload Helper
-- -----------------------------------------------------------------------------
create or replace function private._nex4up_s7_check_rate_limit(
  p_rate_key text,
  p_mode text default 'check',
  p_max_attempts int default 8,
  p_window_seconds int default 900
)
returns jsonb
language plpgsql
security definer
set search_path = public, private
as $fn$
declare
  v_key text := left(lower(trim(coalesce(p_rate_key, ''))), 200);
  v_mode text := lower(trim(coalesce(p_mode, 'check')));
  v_max int := greatest(1, coalesce(p_max_attempts, 8));
  v_win int := greatest(60, coalesce(p_window_seconds, 900));
  v_row private.nex4up_auth_rate_limits%rowtype;
  v_new_count int;
  v_lock timestamptz;
begin
  if v_key = '' then
    return jsonb_build_object('allowed', true);
  end if;

  if v_mode = 'reset' then
    delete from private.nex4up_auth_rate_limits where rate_key = v_key;
    return jsonb_build_object('allowed', true);
  end if;

  select * into v_row
  from private.nex4up_auth_rate_limits
  where rate_key = v_key
  for update;

  if v_mode = 'check' then
    if v_row.rate_key is not null and v_row.locked_until is not null and v_row.locked_until > now() then
      return jsonb_build_object(
        'allowed', false,
        'retryAfterSec', ceil(extract(epoch from (v_row.locked_until - now())))::int
      );
    end if;
    return jsonb_build_object('allowed', true);
  end if;

  if v_row.rate_key is null or v_row.window_started_at < now() - make_interval(secs => v_win) then
    v_new_count := 1;
    v_lock := null;
    insert into private.nex4up_auth_rate_limits (rate_key, attempt_count, window_started_at, locked_until, updated_at)
    values (v_key, 1, now(), null, now())
    on conflict (rate_key) do update
    set attempt_count = 1,
        window_started_at = now(),
        locked_until = null,
        updated_at = now();
  else
    v_new_count := coalesce(v_row.attempt_count, 0) + 1;
    v_lock := case when v_new_count >= v_max then now() + make_interval(secs => v_win) else v_row.locked_until end;
    update private.nex4up_auth_rate_limits
    set attempt_count = v_new_count,
        locked_until = v_lock,
        updated_at = now()
    where rate_key = v_key;
  end if;

  return jsonb_build_object('allowed', v_lock is null, 'attempts', v_new_count);
end;
$fn$;

create or replace function private._nex4up_s7_build_customer_payload(
  p_email text
)
returns jsonb
language plpgsql
security definer
set search_path = public, private
as $fn$
declare
  v_email text := lower(trim(coalesce(p_email, '')));
  v_cs public.nex4up_customer_state%rowtype;
  v_pr public.nex4up_profiles%rowtype;
  v_tok text := '';
  v_privacy_mode text := 'public';
  v_show_socials boolean := true;
  v_unlocked jsonb := '["frame_default"]'::jsonb;
  v_eq_frame text := 'frame_default';
  v_ga jsonb := '{}'::jsonb;
  v_gp jsonb := '{}'::jsonb;
  v_lifetime int := 0;
begin
  select * into v_cs from public.nex4up_customer_state where customer_email = v_email limit 1;
  select * into v_pr from public.nex4up_profiles where lower(email) = v_email limit 1;

  insert into public.nex4up_chat_threads (email, customer_name, is_registered)
  values (
    v_email,
    left(coalesce(nullif(v_cs.name, ''), v_pr.display_name, ''), 120),
    true
  )
  on conflict (email) do update
  set is_registered = true,
      customer_name = case
        when trim(coalesce(public.nex4up_chat_threads.customer_name, '')) = '' and excluded.customer_name <> ''
        then excluded.customer_name
        else public.nex4up_chat_threads.customer_name
      end,
      updated_at = now()
  returning chat_token into v_tok;

  v_gp := coalesce(v_cs.gamer_profile, '{}'::jsonb);
  v_ga := coalesce(v_cs.gaming_accounts, '{}'::jsonb);
  v_eq_frame := coalesce(nullif(trim(v_pr.equipped_frame_id), ''), nullif(trim(v_cs.equipped_frame), ''), 'frame_default');

  if v_cs.unlocked_frames is not null and jsonb_typeof(v_cs.unlocked_frames) = 'array' and jsonb_array_length(v_cs.unlocked_frames) > 0 then
    v_unlocked := v_cs.unlocked_frames;
  elsif v_pr.unlocked_frames is not null and cardinality(v_pr.unlocked_frames) > 0 then
    v_unlocked := to_jsonb(v_pr.unlocked_frames);
  end if;

  if lower(coalesce(v_cs.privacy_settings->>'privacyMode', '')) in ('public', 'leaderboard_only', 'private') then
    v_privacy_mode := lower(v_cs.privacy_settings->>'privacyMode');
  elsif coalesce(v_pr.public_profile, true) = false then
    v_privacy_mode := 'private';
  end if;

  if v_cs.privacy_settings ? 'showSocialHandles' then
    v_show_socials := coalesce((v_cs.privacy_settings->>'showSocialHandles')::boolean, true);
  end if;

  v_lifetime := coalesce(
    nullif(trim(coalesce(v_cs.loyalty_payload->>'lifetimeEarnedPoints', '')), '')::int,
    v_cs.points_balance,
    v_pr.points_balance_snapshot,
    0
  );

  return jsonb_build_object(
    'email', v_email,
    'name', coalesce(nullif(v_cs.name, ''), nullif(v_pr.display_name, ''), split_part(v_email, '@', 1)),
    'phone', coalesce(v_cs.phone, ''),
    'profileImage', coalesce(v_pr.custom_avatar_url, ''),
    'createdDate', v_pr.created_at,
    'points', coalesce(v_cs.points_balance, v_pr.points_balance_snapshot, 0),
    'lifetimePoints', v_lifetime,
    'totalSpentRM', coalesce(v_cs.total_spent_rm, 0),
    'referralCode', coalesce(v_cs.referral_code, ''),
    'referredBy', coalesce(v_cs.referred_by_code, ''),
    'isSalesperson', coalesce(v_cs.is_salesperson, false),
    'agentCode', coalesce(v_cs.agent_code, ''),
    'salespersonCode', coalesce(v_cs.agent_code, ''),
    'commissionRate', coalesce(v_cs.commission_rate_pct, 0),
    'equippedFrameId', v_eq_frame,
    'unlockedFrames', v_unlocked,
    'badges', coalesce(to_jsonb(v_pr.badges), '[]'::jsonb),
    'privacyMode', v_privacy_mode,
    'publicProfile', (v_privacy_mode = 'public'),
    'showSocialHandles', v_show_socials,
    'robloxUsername', coalesce(nullif(v_pr.roblox_username, ''), nullif(v_gp->>'robloxUsername', ''), v_ga->>'robloxUsername', ''),
    'robloxUserId', coalesce(nullif(v_pr.roblox_user_id, ''), v_gp->>'robloxUserId', ''),
    'robloxAvatarUrl', coalesce(nullif(v_pr.roblox_avatar_url, ''), v_gp->>'robloxAvatarUrl', ''),
    'avatarMode', coalesce(nullif(v_pr.avatar_mode, ''), v_gp->>'avatarMode', 'custom'),
    'instagramHandle', coalesce(nullif(v_pr.instagram_handle, ''), v_gp->>'instagramHandle', ''),
    'tiktokHandle', coalesce(nullif(v_pr.tiktok_handle, ''), v_gp->>'tiktokHandle', ''),
    'youtubeHandle', coalesce(nullif(v_pr.youtube_handle, ''), v_gp->>'youtubeHandle', ''),
    'playstyle', coalesce(nullif(v_pr.playstyle, ''), v_gp->>'playstyle', 'Casual'),
    'bio', coalesce(nullif(v_pr.bio, ''), v_gp->>'bio', ''),
    'favoriteGames', coalesce(to_jsonb(v_pr.favorite_games), v_gp->'favoriteGames', '[]'::jsonb),
    'mlUserId', coalesce(v_ga->>'mlUserId', v_ga->>'ml_user_id', ''),
    'mlZoneId', coalesce(v_ga->>'mlZoneId', v_ga->>'ml_zone_id', ''),
    'pubgUserId', coalesce(v_ga->>'pubgUserId', v_ga->>'pubg_user_id', ''),
    'pubgNickname', coalesce(v_ga->>'pubgNickname', v_ga->>'pubg_nickname', ''),
    'gamingAccounts', v_ga,
    'chatToken', v_tok,
    'sessionToken', v_tok
  );
end;
$fn$;

-- -----------------------------------------------------------------------------
-- 7. Stage 2 Phase 2 Public Customer Auth & Profile Mutation RPCs
-- -----------------------------------------------------------------------------
create or replace function public.nex4up_s7_customer_login(
  p_identifier text,
  p_password text
)
returns jsonb
language plpgsql
security definer
set search_path = public, private
as $fn$
declare
  v_ident text := lower(trim(coalesce(p_identifier, '')));
  v_pwd text := coalesce(p_password, '');
  v_email text := '';
  v_rl jsonb;
  v_dig private.nex4up_legacy_auth_digests%rowtype;
  v_ok boolean := false;
  v_migrated boolean := false;
  v_cust jsonb;
  v_cs public.nex4up_customer_state%rowtype;
  v_match_count int := 0;
begin
  if v_ident = '' or trim(v_pwd) = '' then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'missing_credentials', 'message', 'Please enter your email and password.');
  end if;

  if position('@' in v_ident) > 0 then
    v_email := v_ident;
  else
    select count(*), min(email)
    into v_match_count, v_email
    from (
      select lower(trim(customer_email)) as email
      from public.nex4up_customer_state
      where lower(trim(name)) = v_ident
      union
      select lower(trim(email)) as email
      from public.nex4up_profiles
      where lower(trim(display_name)) = v_ident
         or lower(trim(roblox_username)) = v_ident
    ) m;

    if v_match_count <> 1 then
      v_email := '';
    end if;
  end if;

  v_rl := private._nex4up_s7_check_rate_limit('login:' || coalesce(nullif(v_email, ''), v_ident), 'check', 8, 900);
  if coalesce((v_rl->>'allowed')::boolean, true) = false then
    return jsonb_build_object(
      'ok', false,
      'success', false,
      'error', 'rate_limited',
      'message', 'Too many failed login attempts. Please wait a few minutes before trying again.'
    );
  end if;

  if v_email <> '' then
    select * into v_dig
    from private.nex4up_legacy_auth_digests
    where email = v_email
    for update;
  end if;

  if v_dig.email is not null then
    if v_dig.digest_algo = 'bcrypt' then
      v_ok := (extensions.crypt(v_pwd, v_dig.digest_hex) = v_dig.digest_hex);
    elsif v_dig.digest_algo = 'sha256_gas_keyed' then
      v_ok := (lower(v_dig.digest_hex) = encode(extensions.digest(v_pwd || 'Your_Secret_Key_Change_Me_123!', 'sha256'), 'hex'));
    elsif v_dig.digest_algo = 'sha256' then
      v_ok := (lower(v_dig.digest_hex) = encode(extensions.digest(v_pwd, 'sha256'), 'hex'));
    end if;
  end if;

  if not v_ok then
    perform private._nex4up_s7_check_rate_limit('login:' || coalesce(nullif(v_email, ''), v_ident), 'fail', 8, 900);
    return jsonb_build_object(
      'ok', false,
      'success', false,
      'error', 'invalid_credentials',
      'message', 'Invalid email or password.'
    );
  end if;

  if v_dig.digest_algo <> 'bcrypt' then
    update private.nex4up_legacy_auth_digests
    set digest_hex = extensions.crypt(v_pwd, extensions.gen_salt('bf', 10)),
        digest_algo = 'bcrypt'
    where email = v_email;
    v_migrated := true;
  end if;

  perform private._nex4up_s7_check_rate_limit('login:' || coalesce(nullif(v_email, ''), v_ident), 'reset', 8, 900);

  v_cust := private._nex4up_s7_build_customer_payload(v_email);
  select * into v_cs from public.nex4up_customer_state where customer_email = v_email limit 1;

  return jsonb_build_object(
    'ok', true,
    'success', true,
    'chatToken', coalesce(v_cust->>'chatToken', ''),
    'migratedToBcrypt', v_migrated,
    'customer', v_cust,
    'state', jsonb_build_object(
      'ok', true,
      'found', (v_cs.customer_email is not null),
      'pointsBalance', coalesce(v_cs.points_balance, 0),
      'wishlistIds', coalesce(v_cs.wishlist_ids, '[]'::jsonb),
      'loyalty', v_cs.loyalty_payload,
      'wallet', v_cs.wallet_payload,
      'referral', v_cs.referral_payload,
      'partner', v_cs.partner_payload,
      'updatedAt', v_cs.updated_at
    )
  );
end;
$fn$;

create or replace function public.nex4up_s7_update_customer_password(
  p_email text,
  p_chat_token text,
  p_current_password text,
  p_new_password text
)
returns jsonb
language plpgsql
security definer
set search_path = public, private
as $fn$
declare
  v_email text := lower(trim(coalesce(p_email, '')));
  v_tok text := trim(coalesce(p_chat_token, ''));
  v_cur text := coalesce(p_current_password, '');
  v_new text := coalesce(p_new_password, '');
  v_rl jsonb;
  v_dig private.nex4up_legacy_auth_digests%rowtype;
  v_ok boolean := false;
  v_new_tok text;
begin
  if v_email = '' or v_tok = '' or not exists (
    select 1 from public.nex4up_chat_threads
    where email = v_email and chat_token = v_tok and is_registered = true
  ) then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_token', 'message', 'Session verification required. Please sign in again.');
  end if;

  if length(trim(v_new)) < 6 or length(v_new) > 128 then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'weak_password', 'message', 'New password must be between 6 and 128 characters.');
  end if;

  v_rl := private._nex4up_s7_check_rate_limit('pwdchg:' || v_email, 'check', 6, 900);
  if coalesce((v_rl->>'allowed')::boolean, true) = false then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'rate_limited', 'message', 'Too many password attempts. Please wait a few minutes.');
  end if;

  select * into v_dig from private.nex4up_legacy_auth_digests where email = v_email for update;
  if v_dig.email is not null then
    if v_dig.digest_algo = 'bcrypt' then
      v_ok := (extensions.crypt(v_cur, v_dig.digest_hex) = v_dig.digest_hex);
    elsif v_dig.digest_algo = 'sha256_gas_keyed' then
      v_ok := (lower(v_dig.digest_hex) = encode(extensions.digest(v_cur || 'Your_Secret_Key_Change_Me_123!', 'sha256'), 'hex'));
    elsif v_dig.digest_algo = 'sha256' then
      v_ok := (lower(v_dig.digest_hex) = encode(extensions.digest(v_cur, 'sha256'), 'hex'));
    end if;
  end if;

  if not v_ok then
    perform private._nex4up_s7_check_rate_limit('pwdchg:' || v_email, 'fail', 6, 900);
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_current_password', 'message', 'Current password is incorrect.');
  end if;

  perform private._nex4up_s7_check_rate_limit('pwdchg:' || v_email, 'reset', 6, 900);

  update private.nex4up_legacy_auth_digests
  set digest_hex = extensions.crypt(v_new, extensions.gen_salt('bf', 10)),
      digest_algo = 'bcrypt'
  where email = v_email;

  v_new_tok := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
  update public.nex4up_chat_threads
  set chat_token = v_new_tok,
      updated_at = now()
  where email = v_email;

  return jsonb_build_object(
    'ok', true,
    'success', true,
    'chatToken', v_new_tok,
    'sessionToken', v_new_tok,
    'message', 'Password updated successfully!'
  );
end;
$fn$;

create or replace function public.nex4up_s7_update_customer_profile(
  p_email text,
  p_chat_token text,
  p_name text,
  p_phone text default '',
  p_profile_image text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, private
as $fn$
declare
  v_email text := lower(trim(coalesce(p_email, '')));
  v_tok text := trim(coalesce(p_chat_token, ''));
  v_name text := left(trim(coalesce(p_name, '')), 120);
  v_phone text := left(trim(coalesce(p_phone, '')), 40);
  v_img text := case when p_profile_image is null then null else trim(p_profile_image) end;
  v_cust jsonb;
begin
  if v_email = '' or v_tok = '' or not exists (
    select 1 from public.nex4up_chat_threads
    where email = v_email and chat_token = v_tok and is_registered = true
  ) then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_token', 'message', 'Session verification required.');
  end if;

  if v_name = '' then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'name_required', 'message', 'Name is required.');
  end if;

  if v_img is not null and v_img <> '' then
    if v_img !~* '^(https?://|data:image/(jpeg|jpg|png|webp|gif);base64,)' or length(v_img) > 400000 then
      return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_avatar', 'message', 'Profile image URL is invalid or exceeds 300 KB.');
    end if;
  end if;

  insert into public.nex4up_customer_state (customer_email, name, phone, gamer_profile, updated_at)
  values (v_email, v_name, v_phone, jsonb_build_object('displayName', v_name), now())
  on conflict (customer_email) do update
  set name = excluded.name,
      phone = excluded.phone,
      gamer_profile = coalesce(public.nex4up_customer_state.gamer_profile, '{}'::jsonb) || jsonb_build_object('displayName', excluded.name),
      updated_at = now();

  insert into public.nex4up_profiles (email, display_name, custom_avatar_url, updated_at)
  values (v_email, v_name, coalesce(v_img, ''), now())
  on conflict (email) do update
  set display_name = excluded.display_name,
      custom_avatar_url = case when v_img is not null then v_img else public.nex4up_profiles.custom_avatar_url end,
      updated_at = now();

  update public.nex4up_chat_threads
  set customer_name = v_name,
      updated_at = now()
  where email = v_email;

  v_cust := private._nex4up_s7_build_customer_payload(v_email);

  return jsonb_build_object(
    'ok', true,
    'success', true,
    'profileImage', coalesce(v_cust->>'profileImage', ''),
    'customer', v_cust
  );
end;
$fn$;

create or replace function public.nex4up_s7_update_privacy_settings(
  p_email text,
  p_chat_token text,
  p_privacy_mode text default 'public',
  p_show_social_handles boolean default true
)
returns jsonb
language plpgsql
security definer
set search_path = public, private
as $fn$
declare
  v_email text := lower(trim(coalesce(p_email, '')));
  v_tok text := trim(coalesce(p_chat_token, ''));
  v_raw_mode text := lower(trim(coalesce(p_privacy_mode, 'public')));
  v_mode text := case when v_raw_mode in ('private', 'leaderboard_only') then v_raw_mode else 'public' end;
  v_show boolean := coalesce(p_show_social_handles, true);
  v_pub boolean := (v_mode = 'public');
  v_priv_obj jsonb := jsonb_build_object('privacyMode', v_mode, 'showSocialHandles', v_show);
  v_cust jsonb;
begin
  if v_email = '' or v_tok = '' or not exists (
    select 1 from public.nex4up_chat_threads
    where email = v_email and chat_token = v_tok and is_registered = true
  ) then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_token', 'message', 'Please sign in again to update your privacy settings.');
  end if;

  update public.nex4up_customer_state
  set privacy_settings = v_priv_obj,
      updated_at = now()
  where customer_email = v_email;

  update public.nex4up_profiles
  set public_profile = v_pub,
      updated_at = now()
  where lower(email) = v_email;

  if to_regclass('public.nex4up_social_state') is not null then
    update public.nex4up_social_state
    set privacy = v_priv_obj,
        updated_at = now()
    where customer_email = v_email;
  end if;

  v_cust := private._nex4up_s7_build_customer_payload(v_email);

  return jsonb_build_object(
    'ok', true,
    'success', true,
    'privacyMode', v_mode,
    'publicProfile', v_pub,
    'showSocialHandles', v_show,
    'message', 'Community privacy settings updated.',
    'customer', v_cust
  );
end;
$fn$;

create or replace function public.nex4up_s7_update_gamer_profile(
  p_email text,
  p_chat_token text,
  p_payload jsonb default '{}'::jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public, private
as $fn$
declare
  v_email text := lower(trim(coalesce(p_email, '')));
  v_tok text := trim(coalesce(p_chat_token, ''));
  v_p jsonb := coalesce(p_payload, '{}'::jsonb);
  v_rbx_user text := left(trim(coalesce(v_p->>'robloxUsername', '')), 80);
  v_rbx_id text := left(trim(coalesce(v_p->>'robloxUserId', '')), 60);
  v_rbx_avatar text := left(trim(coalesce(v_p->>'robloxAvatarUrl', '')), 500);
  v_avatar_mode text := case when lower(trim(coalesce(v_p->>'avatarMode', ''))) = 'roblox' then 'roblox' else 'custom' end;
  v_ig text := left(trim(coalesce(v_p->>'instagramHandle', '')), 80);
  v_tt text := left(trim(coalesce(v_p->>'tiktokHandle', '')), 80);
  v_yt text := left(trim(coalesce(v_p->>'youtubeHandle', '')), 80);
  v_play text := left(coalesce(nullif(trim(v_p->>'playstyle'), ''), 'Casual'), 40);
  v_bio text := left(trim(coalesce(v_p->>'bio', '')), 300);
  v_favs text[];
  v_pub boolean := coalesce((v_p->>'publicProfile')::boolean, true);
  v_cust jsonb;
begin
  if v_email = '' or v_tok = '' or not exists (
    select 1 from public.nex4up_chat_threads
    where email = v_email and chat_token = v_tok and is_registered = true
  ) then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_token', 'message', 'Session verification required.');
  end if;

  if jsonb_typeof(v_p->'favoriteGames') = 'array' then
    select coalesce(array_agg(left(trim(x.val), 60)), array[]::text[])
    into v_favs
    from jsonb_array_elements_text(v_p->'favoriteGames') as x(val)
    where trim(x.val) <> '';
  else
    v_favs := array[]::text[];
  end if;

  update public.nex4up_customer_state
  set gamer_profile = coalesce(gamer_profile, '{}'::jsonb) || jsonb_build_object(
        'robloxUsername', v_rbx_user,
        'robloxUserId', v_rbx_id,
        'robloxAvatarUrl', v_rbx_avatar,
        'avatarMode', v_avatar_mode,
        'instagramHandle', v_ig,
        'tiktokHandle', v_tt,
        'youtubeHandle', v_yt,
        'playstyle', v_play,
        'bio', v_bio,
        'favoriteGames', to_jsonb(v_favs)
      ),
      privacy_settings = case
        when v_p ? 'publicProfile' then
          coalesce(privacy_settings, '{}'::jsonb) || jsonb_build_object(
            'privacyMode', case
              when v_pub then 'public'
              when coalesce(privacy_settings->>'privacyMode', '') = 'leaderboard_only' then 'leaderboard_only'
              else 'private'
            end
          )
        else privacy_settings
      end,
      updated_at = now()
  where customer_email = v_email;

  update public.nex4up_profiles
  set roblox_username = v_rbx_user,
      roblox_user_id = v_rbx_id,
      roblox_avatar_url = v_rbx_avatar,
      avatar_mode = v_avatar_mode,
      instagram_handle = v_ig,
      tiktok_handle = v_tt,
      youtube_handle = v_yt,
      playstyle = v_play,
      bio = v_bio,
      favorite_games = v_favs,
      public_profile = case when v_p ? 'publicProfile' then v_pub else public_profile end,
      updated_at = now()
  where lower(email) = v_email;

  v_cust := private._nex4up_s7_build_customer_payload(v_email);

  return jsonb_build_object('ok', true, 'success', true, 'customer', v_cust);
end;
$fn$;

create or replace function public.nex4up_s7_save_gaming_accounts(
  p_email text,
  p_chat_token text,
  p_payload jsonb default '{}'::jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public, private
as $fn$
declare
  v_email text := lower(trim(coalesce(p_email, '')));
  v_tok text := trim(coalesce(p_chat_token, ''));
  v_p jsonb := coalesce(p_payload, '{}'::jsonb);
  v_rbx text := left(trim(coalesce(v_p->>'robloxUsername', '')), 80);
  v_ml_u text := left(trim(coalesce(v_p->>'mlUserId', '')), 40);
  v_ml_z text := left(trim(coalesce(v_p->>'mlZoneId', '')), 20);
  v_pubg_u text := left(trim(coalesce(v_p->>'pubgUserId', '')), 40);
  v_pubg_n text := left(trim(coalesce(v_p->>'pubgNickname', '')), 80);
  v_ga jsonb;
  v_cust jsonb;
begin
  if v_email = '' or v_tok = '' or not exists (
    select 1 from public.nex4up_chat_threads
    where email = v_email and chat_token = v_tok and is_registered = true
  ) then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_token', 'message', 'Sign in to save Gaming Accounts.');
  end if;

  v_ga := jsonb_build_object(
    'robloxUsername', v_rbx,
    'mlUserId', v_ml_u,
    'mlZoneId', v_ml_z,
    'pubgUserId', v_pubg_u,
    'pubgNickname', v_pubg_n
  );

  update public.nex4up_customer_state
  set gaming_accounts = coalesce(gaming_accounts, '{}'::jsonb) || v_ga,
      gamer_profile = case
        when v_rbx <> '' then coalesce(gamer_profile, '{}'::jsonb) || jsonb_build_object('robloxUsername', v_rbx)
        else gamer_profile
      end,
      updated_at = now()
  where customer_email = v_email;

  if v_rbx <> '' then
    update public.nex4up_profiles
    set roblox_username = v_rbx,
        updated_at = now()
    where lower(email) = v_email;
  end if;

  v_cust := private._nex4up_s7_build_customer_payload(v_email);

  return jsonb_build_object(
    'ok', true,
    'success', true,
    'message', 'Gaming accounts saved!',
    'customer', v_cust
  );
end;
$fn$;

create or replace function public.nex4up_s7_equip_profile_frame(
  p_email text,
  p_chat_token text,
  p_frame_id text default 'frame_default'
)
returns jsonb
language plpgsql
security definer
set search_path = public, private
as $fn$
declare
  v_email text := lower(trim(coalesce(p_email, '')));
  v_tok text := trim(coalesce(p_chat_token, ''));
  v_fid text := coalesce(nullif(left(trim(coalesce(p_frame_id, '')), 60), ''), 'frame_default');
  v_cs public.nex4up_customer_state%rowtype;
  v_pr public.nex4up_profiles%rowtype;
  v_owned boolean := false;
  v_cust jsonb;
begin
  if v_email = '' or v_tok = '' or not exists (
    select 1 from public.nex4up_chat_threads
    where email = v_email and chat_token = v_tok and is_registered = true
  ) then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_token', 'message', 'Please log out and sign in once to equip or redeem frames.');
  end if;

  select * into v_cs from public.nex4up_customer_state where customer_email = v_email limit 1;
  select * into v_pr from public.nex4up_profiles where lower(email) = v_email limit 1;

  v_owned := (v_fid = 'frame_default')
             or exists (
               select 1 from jsonb_array_elements_text(coalesce(v_cs.unlocked_frames, '[]'::jsonb)) as x(val)
               where x.val = v_fid
             )
             or (v_pr.unlocked_frames is not null and v_fid = any(v_pr.unlocked_frames));

  if not v_owned then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'frame_locked', 'message', 'Redeem or unlock this profile frame before equipping it.');
  end if;

  update public.nex4up_customer_state
  set equipped_frame = v_fid,
      updated_at = now()
  where customer_email = v_email;

  update public.nex4up_profiles
  set equipped_frame_id = v_fid,
      updated_at = now()
  where lower(email) = v_email;

  v_cust := private._nex4up_s7_build_customer_payload(v_email);

  return jsonb_build_object(
    'ok', true,
    'success', true,
    'equippedFrameId', v_fid,
    'message', case when v_fid = 'frame_default' then 'Reset to Default Frame.' else 'Profile frame equipped!' end,
    'customer', v_cust
  );
end;
$fn$;

-- -----------------------------------------------------------------------------
-- 8. Explicit Function Privilege Matrix & Schema Reload
-- -----------------------------------------------------------------------------
revoke all on function private._nex4up_s7_check_rate_limit(text, text, int, int) from public, anon, authenticated;
grant execute on function private._nex4up_s7_check_rate_limit(text, text, int, int) to service_role;

revoke all on function private._nex4up_s7_build_customer_payload(text) from public, anon, authenticated;
grant execute on function private._nex4up_s7_build_customer_payload(text) to service_role;

revoke all on function public._nex4up_s6_cleanup_temp_receipts() from public, anon, authenticated;
grant execute on function public._nex4up_s6_cleanup_temp_receipts() to service_role;

revoke all on function public.nex4up_s2_service_upsert_order(jsonb) from public, anon, authenticated;
grant execute on function public.nex4up_s2_service_upsert_order(jsonb) to service_role;

revoke all on function public.nex4up_s2_service_backfill_orders(text, jsonb) from public, anon, authenticated;
grant execute on function public.nex4up_s2_service_backfill_orders(text, jsonb) to service_role;

revoke all on function public.nex4up_s4_service_upsert_admin_order(jsonb) from public, anon, authenticated;
grant execute on function public.nex4up_s4_service_upsert_admin_order(jsonb) to service_role;

revoke all on function public.nex4up_s4_service_backfill_admin_orders(jsonb) from public, anon, authenticated;
grant execute on function public.nex4up_s4_service_backfill_admin_orders(jsonb) to service_role;

grant execute on function public.nex4up_s6_validate_order_for_receipt(text, text) to anon, authenticated, service_role;
grant execute on function public.nex4up_s6_submit_payment_receipt(text, text, text, text, text, text, numeric, text) to anon, authenticated, service_role;
grant execute on function public.nex4up_s2_get_my_orders(text, text, int) to anon, authenticated, service_role;
grant execute on function public.nex4up_s4_admin_get_orders(text, int) to anon, authenticated, service_role;

grant execute on function public.nex4up_s7_customer_login(text, text) to anon, authenticated, service_role;
grant execute on function public.nex4up_s7_update_customer_password(text, text, text, text) to anon, authenticated, service_role;
grant execute on function public.nex4up_s7_update_customer_profile(text, text, text, text, text) to anon, authenticated, service_role;
grant execute on function public.nex4up_s7_update_privacy_settings(text, text, text, boolean) to anon, authenticated, service_role;
grant execute on function public.nex4up_s7_update_gamer_profile(text, text, jsonb) to anon, authenticated, service_role;
grant execute on function public.nex4up_s7_save_gaming_accounts(text, text, jsonb) to anon, authenticated, service_role;
grant execute on function public.nex4up_s7_equip_profile_frame(text, text, text) to anon, authenticated, service_role;

notify pgrst, 'reload schema';

select jsonb_build_object(
  'status', 'stage7_s2_receipt_and_auth_rpcs_applied',
  'orders_live_with_receipt', (select count(*) from public.nex4up_orders_live where has_receipt = true),
  'admin_orders_with_receipt', (select count(*) from public.nex4up_admin_orders where has_receipt = true),
  'temp_receipts_total', (select count(*) from public.nex4up_temp_receipts),
  'temp_receipts_with_url_or_data', (select count(*) from public.nex4up_temp_receipts where coalesce(nullif(drive_url, ''), nullif(temp_data_url, '')) is not null),
  's7_public_rpcs', (
    select count(*) from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname like 'nex4up_s7_%'
  ),
  'submit_receipt_args', (
    select pg_get_function_arguments(p.oid)
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname = 'nex4up_s6_submit_payment_receipt'
    limit 1
  )
) as verification_summary;
