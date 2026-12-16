-- =============================================================================
-- NEX4UP Stage 4: Atomic Checkout Order Placement, Robux FIFO, Fulfilment & Gift Codes
-- Target Project: sgmyphflffpeqjmivfwq (Production)
-- Date: 2026-12-16
-- Functions Defined / Upgraded:
--   0. ALTER public.nex4up_gift_codes ALTER COLUMN source_sheet_row DROP NOT NULL
--   1. public.nex4up_s7_get_robux_stock_for_checkout
--   2a. private._nex4up_s7_apply_order_promo_and_points
--   2b. public.nex4up_s7_place_order_atomic
--   3a. private._nex4up_s7_handle_order_paid_side_effects
--   3b. private._nex4up_s7_handle_order_cancel_side_effects
--   3c. public.nex4up_s6_admin_update_order_status (upgraded w/ cashback, FIFO & cancel recovery)
--   4. public.nex4up_s7_admin_get_order_requirements
--   5. public.nex4up_s7_admin_get_gift_codes_for_order
--   6. public.nex4up_s7_admin_assign_gift_code
--   7. public.nex4up_s7_admin_auto_expire_unpaid_orders
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 0. Schema Guard: Allow Live Admin-Assigned Gift Codes Without Sheet Row ID
-- -----------------------------------------------------------------------------
alter table public.nex4up_gift_codes
  alter column source_sheet_row drop not null;

-- -----------------------------------------------------------------------------
-- 1. Live Robux Batch Availability Check for Checkout (~50 ms)
-- -----------------------------------------------------------------------------
create or replace function public.nex4up_s7_get_robux_stock_for_checkout(
  p_requested_robux int default 0
)
returns jsonb
language plpgsql
security definer
set search_path = public, private
as $fn$
declare
  v_req int := greatest(0, coalesce(p_requested_robux, 0));
  v_total_rem int := 0;
  v_reserved int := 0;
  v_avail int := 0;
  v_shortage int := 0;
begin
  select coalesce(sum(robux_remaining), 0)::int
  into v_total_rem
  from public.nex4up_robux_batches
  where robux_remaining > 0;

  select coalesce(sum(robux_qty), 0)::int
  into v_reserved
  from public.nex4up_admin_orders
  where robux_qty > 0
    and lower(trim(coalesce(payment_status, ''))) in ('awaiting payment', 'pending', 'awaiting verification')
    and lower(trim(coalesce(fulfilment_status, ''))) not in ('shipped', 'delivered', 'completed', 'cancelled');

  v_avail := greatest(0, v_total_rem - v_reserved);
  v_shortage := greatest(0, v_req - v_avail);

  return jsonb_build_object(
    'ok', true,
    'success', true,
    'totalRemaining', v_total_rem,
    'reservedPending', v_reserved,
    'available', v_avail,
    'requested', v_req,
    'shortage', v_shortage,
    'sufficient', (v_avail >= v_req)
  );
end;
$fn$;

-- -----------------------------------------------------------------------------
-- 2a. Private Helper: Promo, Reward Voucher, Wallet Points & Sales Commission
-- -----------------------------------------------------------------------------
create or replace function private._nex4up_s7_apply_order_promo_and_points(
  p_oid text,
  p_email text,
  p_promo_code text,
  p_discount_rm numeric,
  p_pts_redeemed int,
  p_agent_code text,
  p_total_rm numeric,
  p_shipping_rm numeric
)
returns jsonb
language plpgsql
security definer
set search_path = public, private
as $fn$
declare
  v_oid text := upper(trim(coalesce(p_oid, '')));
  v_email text := lower(trim(coalesce(p_email, '')));
  v_promo text := upper(trim(coalesce(p_promo_code, '')));
  v_disc numeric(10,2) := greatest(0, coalesce(p_discount_rm, 0));
  v_pts_req int := greatest(0, coalesce(p_pts_redeemed, 0));
  v_agent text := left(upper(trim(coalesce(p_agent_code, ''))), 40);
  v_tot numeric(10,2) := greatest(0, coalesce(p_total_rm, 0));
  v_ship numeric(10,2) := greatest(0, coalesce(p_shipping_rm, 0));
  v_cs public.nex4up_customer_state%rowtype;
  v_pr public.nex4up_profiles%rowtype;
  v_agent_cs public.nex4up_customer_state%rowtype;
  v_cur_pts int := 0;
  v_deduct int := 0;
  v_new_pts int := 0;
  v_comm_net numeric(10,2);
  v_comm_rm numeric(10,2);
begin
  if v_promo <> '' and not exists (
    select 1 from public.nex4up_coupon_redemptions
    where upper(order_id) = v_oid
      and upper(coupon_code) = v_promo
      and coalesce(status, 'Applied') <> 'Voided'
  ) then
    insert into public.nex4up_coupon_redemptions (
      source_row_key, coupon_code, customer_email, order_id, discount_rm, status, used_at, created_at
    )
    values (
      'order:' || v_oid || ':' || v_promo,
      v_promo,
      v_email,
      v_oid,
      v_disc,
      'Applied',
      now(),
      now()
    )
    on conflict (source_row_key) do nothing;

    update public.nex4up_promo_codes
    set used_count = used_count + 1,
        updated_at = now()
    where upper(code) = v_promo;

    update public.nex4up_reward_vouchers
    set status = 'used',
        used_order_id = v_oid,
        used_at = now(),
        updated_at = now()
    where upper(voucher_code) = v_promo
      and status = 'active';
  end if;

  select * into v_cs from public.nex4up_customer_state where customer_email = v_email for update;
  select * into v_pr from public.nex4up_profiles where lower(email) = v_email limit 1;
  v_cur_pts := greatest(0, coalesce(v_cs.points_balance, v_pr.points_balance_snapshot, 0));
  v_new_pts := v_cur_pts;

  if v_pts_req > 0 and not exists (
    select 1 from public.nex4up_wallet_ledger
    where idempotency_key = 'order_redeem:' || v_oid
  ) then
    v_deduct := least(v_cur_pts, v_pts_req);
    v_new_pts := greatest(0, v_cur_pts - v_deduct);

    if v_deduct > 0 then
      insert into public.nex4up_wallet_ledger (
        idempotency_key, customer_email, delta_points, balance_after, reason, reference_id, entry_source, created_at
      )
      values (
        'order_redeem:' || v_oid,
        v_email,
        -v_deduct,
        v_new_pts,
        'Redeemed Points at Checkout (' || v_oid || ')',
        v_oid,
        'live_transaction',
        now()
      )
      on conflict (idempotency_key) do nothing;

      insert into public.nex4up_customer_state (customer_email, points_balance, updated_at)
      values (v_email, v_new_pts, now())
      on conflict (customer_email) do update
      set points_balance = v_new_pts,
          wallet_payload = null,
          loyalty_payload = null,
          updated_at = now();

      update public.nex4up_profiles
      set points_balance_snapshot = v_new_pts,
          updated_at = now()
      where lower(email) = v_email;
    end if;
  end if;

  if v_agent <> '' then
    select * into v_agent_cs
    from public.nex4up_customer_state
    where upper(trim(coalesce(agent_code, ''))) = v_agent
      and is_salesperson = true
    limit 1;

    if v_agent_cs.customer_email is not null and lower(v_agent_cs.customer_email) <> v_email then
      v_comm_net := greatest(0, v_tot - v_ship);
      v_comm_rm := round((v_comm_net * coalesce(v_agent_cs.commission_rate_pct, 0) / 100.0)::numeric, 2);
      insert into public.nex4up_sales_commissions (
        source_commission_key, order_id, agent_email, agent_code, order_net_rm,
        commission_rate_pct, commission_rm, status, created_at, updated_at
      )
      values (
        'comm:' || v_oid,
        v_oid,
        lower(v_agent_cs.customer_email),
        v_agent,
        v_comm_net,
        coalesce(v_agent_cs.commission_rate_pct, 0),
        v_comm_rm,
        'pending',
        now(),
        now()
      )
      on conflict (order_id) do nothing;
    end if;
  end if;

  return jsonb_build_object(
    'pointsDeducted', v_deduct,
    'newPointsBalance', v_new_pts,
    'customerName', coalesce(v_cs.name, v_pr.display_name, '')
  );
end;
$fn$;

-- -----------------------------------------------------------------------------
-- 2b. Atomic Customer Order Placement RPC (~100 ms)
-- -----------------------------------------------------------------------------
create or replace function public.nex4up_s7_place_order_atomic(
  p_order jsonb,
  p_chat_token text default ''
)
returns jsonb
language plpgsql
security definer
set search_path = public, private
as $fn$
declare
  v_oid text := upper(trim(coalesce(p_order->>'order_id', '')));
  v_email text := lower(trim(coalesce(p_order->>'customer_email', '')));
  v_tok text := trim(coalesce(p_chat_token, ''));
  v_sub_tok text := nullif(left(trim(coalesce(p_order->>'submission_token', '')), 120), '');
  v_cname text := left(trim(coalesce(p_order->>'customer_name', '')), 120);
  v_phone text := left(trim(coalesce(p_order->>'phone', '')), 40);
  v_pm text := left(coalesce(nullif(trim(coalesce(p_order->>'payment_method', '')), ''), 'MAE'), 80);
  v_mkey text := left(coalesce(nullif(trim(coalesce(p_order->>'method_key', '')), ''), 'mae'), 40);
  v_items_summary text := left(coalesce(p_order->>'items_summary', ''), 1000);
  v_items_jsonb jsonb := case when jsonb_typeof(p_order->'items_jsonb') = 'array' then p_order->'items_jsonb' else '[]'::jsonb end;
  v_reqs_jsonb jsonb := case when jsonb_typeof(p_order->'requirements_jsonb') in ('object', 'array') then p_order->'requirements_jsonb' else '[]'::jsonb end;
  v_fmt_reqs jsonb := case when jsonb_typeof(p_order->'_requirements') = 'array' then p_order->'_requirements' else '[]'::jsonb end;
  v_game_ids jsonb := case when jsonb_typeof(p_order->'game_ids') = 'object' then p_order->'game_ids' else '{}'::jsonb end;
  v_ship jsonb := case when jsonb_typeof(p_order->'shipping_data') = 'object' then p_order->'shipping_data' else '{}'::jsonb end;
  v_subtotal_rm numeric(10,2) := greatest(0, coalesce(nullif(trim(coalesce(p_order->>'subtotal_rm', '')), '')::numeric, 0));
  v_discount_rm numeric(10,2) := greatest(0, coalesce(nullif(trim(coalesce(p_order->>'discount_rm', '')), '')::numeric, 0));
  v_shipping_rm numeric(10,2) := greatest(0, coalesce(nullif(trim(coalesce(p_order->>'shipping_fee_rm', '')), '')::numeric, 0));
  v_total_rm numeric(10,2) := greatest(0, coalesce(nullif(trim(coalesce(p_order->>'total_rm', '')), '')::numeric, 0));
  v_pts_redeemed int := greatest(0, coalesce(nullif(trim(coalesce(p_order->>'points_redeemed', '')), '')::int, 0));
  v_promo_code text := upper(trim(coalesce(p_order->>'promo_code', '')));
  v_agent_code text := left(upper(trim(coalesce(p_order->>'agent_code', ''))), 40);
  v_robux_qty int := greatest(0, coalesce(nullif(trim(coalesce(p_order->>'robux_qty', '')), '')::int, 0));
  v_backorder_acc boolean := coalesce((p_order->>'backorder_accepted')::boolean, false);
  v_backorder_qty int := 0;
  v_avail_robux int := 0;
  v_existing_adm public.nex4up_admin_orders%rowtype;
  v_item jsonb;
  v_prod_cost numeric(10,2);
  v_total_cost numeric(10,2) := 0;
  v_rbx_unit_cost numeric(12,6) := 0.0285;
  v_profit_rm numeric(10,2) := 0;
  v_date_str text := to_char(now() at time zone 'Asia/Kuala_Lumpur', 'YYYY-MM-DD HH24:MI:SS');
  v_fx jsonb;
  v_deduct int := 0;
  v_new_pts int := 0;
  v_adm_payload jsonb;
  v_live_payload jsonb;
begin
  if v_oid = '' or v_oid !~ '^ORD-[0-9]{8}-[A-Z0-9]{3,12}$' then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_order_id', 'message', 'Invalid order ID format.');
  end if;

  if v_email = '' or v_tok = '' or not exists (
    select 1 from public.nex4up_chat_threads
    where email = v_email and chat_token = v_tok and is_registered = true
  ) then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_token', 'message', 'Please sign in again before placing an order.');
  end if;

  if v_sub_tok is not null then
    select * into v_existing_adm
    from public.nex4up_admin_orders
    where idempotency_key = v_sub_tok
    limit 1;
  end if;

  if v_existing_adm.order_id is null then
    select * into v_existing_adm
    from public.nex4up_admin_orders
    where upper(order_id) = v_oid
    for update;
  end if;

  if v_existing_adm.order_id is not null and coalesce(v_existing_adm.version_no, 1) >= 2 then
    return jsonb_build_object(
      'ok', true,
      'success', true,
      'idempotentReplay', true,
      'orderId', v_existing_adm.order_id,
      'chatToken', v_tok
    );
  end if;

  if v_robux_qty > 0 then
    v_avail_robux := greatest(0, coalesce((public.nex4up_s7_get_robux_stock_for_checkout(v_robux_qty)->>'available')::int, 0));
    if v_avail_robux < v_robux_qty then
      if not v_backorder_acc then
        return jsonb_build_object(
          'ok', false,
          'success', false,
          'error', 'robux_shortage',
          'available', v_avail_robux,
          'requested', v_robux_qty,
          'message', 'Insufficient instant Robux stock (' || v_avail_robux || ' available, ' || v_robux_qty || ' required).'
        );
      end if;
      v_backorder_qty := v_robux_qty - v_avail_robux;
    end if;

    select coalesce(sum(cost_rm) / nullif(sum(robux_purchased), 0), 0.0285)
    into v_rbx_unit_cost
    from public.nex4up_robux_batches;
  end if;

  for v_item in select value from jsonb_array_elements(v_items_jsonb) loop
    v_prod_cost := 0;
    select coalesce(cost, 0) into v_prod_cost
    from public.nex4up_products
    where id::text = trim(coalesce(v_item->>'id', ''))
    limit 1;

    update public.nex4up_products
    set quantity = greatest(0, quantity - greatest(1, coalesce((v_item->>'quantity')::int, 1))),
        updated_at = now()
    where id::text = trim(coalesce(v_item->>'id', ''));

    v_total_cost := v_total_cost + (coalesce(v_prod_cost, 0) * greatest(1, coalesce((v_item->>'quantity')::int, 1)));
  end loop;

  if v_total_cost <= 0 and v_robux_qty > 0 then
    v_total_cost := round((v_robux_qty * v_rbx_unit_cost)::numeric, 2);
  end if;

  v_profit_rm := round((greatest(0, v_total_rm - v_shipping_rm) - v_total_cost)::numeric, 2);

  v_fx := private._nex4up_s7_apply_order_promo_and_points(
    v_oid, v_email, v_promo_code, v_discount_rm, v_pts_redeemed, v_agent_code, v_total_rm, v_shipping_rm
  );
  v_deduct := coalesce((v_fx->>'pointsDeducted')::int, 0);
  v_new_pts := coalesce((v_fx->>'newPointsBalance')::int, 0);
  if v_cname = '' then
    v_cname := left(coalesce(nullif(v_fx->>'customerName', ''), split_part(v_email, '@', 1)), 120);
  end if;

  v_adm_payload := jsonb_build_object(
    'Order ID', v_oid,
    'Date', v_date_str,
    'Customer Name', v_cname,
    'Email', v_email,
    'Phone', v_phone,
    'Items', v_items_summary,
    'Subtotal (RM)', v_subtotal_rm,
    'Discount (RM)', v_discount_rm,
    'Promo Code', v_promo_code,
    'Points Redeemed', v_deduct,
    'Shipping Fee (RM)', v_shipping_rm,
    'Total (RM)', v_total_rm,
    'Cost (RM)', v_total_cost,
    'Profit', v_profit_rm,
    'Payment Method', v_pm,
    'Payment Status', 'Awaiting Payment',
    'Fulfilment Status', '',
    'Receipt Number', '',
    'Receipt URL', ''
  ) || jsonb_build_object(
    'Roblox Username', coalesce(v_game_ids->'roblox'->>'robloxUsername', ''),
    'Roblox Nickname', coalesce(v_game_ids->'roblox'->>'robloxNickname', ''),
    'ML User ID', coalesce(v_game_ids->'ml'->>'mlUserId', ''),
    'ML Zone ID', coalesce(v_game_ids->'ml'->>'mlZoneId', ''),
    'PUBG User ID', coalesce(v_game_ids->'pubg'->>'pubgUserId', ''),
    'PUBG Nickname', coalesce(v_game_ids->'pubg'->>'pubgNickname', ''),
    'Other Account ID', coalesce(v_game_ids->'other'->>'otherAccountId', ''),
    'Shipping Name', coalesce(v_ship->>'name', ''),
    'Shipping Phone', coalesce(v_ship->>'phone', ''),
    'Shipping Address', coalesce(v_ship->>'address', ''),
    'Shipping City', coalesce(v_ship->>'city', ''),
    'Shipping State', coalesce(v_ship->>'state', ''),
    'Shipping Postcode', coalesce(v_ship->>'postcode', ''),
    'Robux Required', v_robux_qty,
    'Robux Backorder', v_backorder_qty,
    '_requirements', v_fmt_reqs,
    '_customerStatus', 'Awaiting Payment',
    '_tab', 'To Pay'
  );

  v_live_payload := (v_adm_payload - 'Cost (RM)' - 'Total Cost (RM)' - 'Profit' - 'Phone' - 'Admin Notes' - 'Internal Notes');

  insert into public.nex4up_admin_orders (
    order_id, customer_email, payment_status, fulfilment_status, payment_method,
    total_rm, has_receipt, order_payload, items_jsonb, requirements_jsonb,
    subtotal_rm, discount_rm, points_redeemed, shipping_fee_rm, promo_code,
    agent_code, cost_rm, profit_rm, robux_qty, backorder_robux_qty,
    idempotency_key, version_no, created_at, updated_at
  )
  values (
    v_oid, v_email, 'Awaiting Payment', '', v_pm,
    v_total_rm, false, v_adm_payload, v_items_jsonb, v_reqs_jsonb,
    v_subtotal_rm, v_discount_rm, v_deduct, v_shipping_rm, v_promo_code,
    v_agent_code, v_total_cost, v_profit_rm, v_robux_qty, v_backorder_qty,
    v_sub_tok, 2, now(), now()
  )
  on conflict (order_id) do update
  set customer_email = excluded.customer_email,
      payment_status = case
        when public._nex4up_s6_status_rank(public.nex4up_admin_orders.payment_status, public.nex4up_admin_orders.fulfilment_status, public.nex4up_admin_orders.has_receipt) > 10
        then public.nex4up_admin_orders.payment_status
        else excluded.payment_status
      end,
      has_receipt = (public.nex4up_admin_orders.has_receipt or excluded.has_receipt),
      order_payload = case
        when public._nex4up_s6_status_rank(public.nex4up_admin_orders.payment_status, public.nex4up_admin_orders.fulfilment_status, public.nex4up_admin_orders.has_receipt) > 10
        then (excluded.order_payload || jsonb_build_object(
          'Payment Status', public.nex4up_admin_orders.payment_status,
          'Fulfilment Status', public.nex4up_admin_orders.fulfilment_status,
          'Receipt Number', coalesce(public.nex4up_admin_orders.order_payload->>'Receipt Number', ''),
          'Receipt URL', coalesce(public.nex4up_admin_orders.order_payload->>'Receipt URL', ''),
          '_customerStatus', coalesce(public.nex4up_admin_orders.order_payload->>'_customerStatus', public.nex4up_admin_orders.payment_status),
          '_tab', coalesce(public.nex4up_admin_orders.order_payload->>'_tab', 'To Ship')
        ))
        else excluded.order_payload
      end,
      items_jsonb = excluded.items_jsonb,
      requirements_jsonb = excluded.requirements_jsonb,
      subtotal_rm = excluded.subtotal_rm,
      discount_rm = excluded.discount_rm,
      points_redeemed = greatest(public.nex4up_admin_orders.points_redeemed, excluded.points_redeemed),
      shipping_fee_rm = excluded.shipping_fee_rm,
      promo_code = case when excluded.promo_code <> '' then excluded.promo_code else public.nex4up_admin_orders.promo_code end,
      agent_code = case when excluded.agent_code <> '' then excluded.agent_code else public.nex4up_admin_orders.agent_code end,
      cost_rm = excluded.cost_rm,
      profit_rm = excluded.profit_rm,
      robux_qty = excluded.robux_qty,
      backorder_robux_qty = excluded.backorder_robux_qty,
      idempotency_key = coalesce(excluded.idempotency_key, public.nex4up_admin_orders.idempotency_key),
      version_no = 2,
      updated_at = now();

  insert into public.nex4up_orders_live (
    order_id, customer_email, payment_status, fulfilment_status, customer_status,
    order_tab, total_rm, payment_method, method_key, items_summary, has_receipt,
    tracking_number, tracking_url, queue_position, order_payload, created_at, updated_at
  )
  values (
    v_oid, v_email, 'Awaiting Payment', '', 'Awaiting Payment',
    'To Pay', v_total_rm, v_pm, v_mkey, v_items_summary, false,
    '', '', null, v_live_payload, now(), now()
  )
  on conflict (order_id) do update
  set customer_email = excluded.customer_email,
      payment_status = case
        when public._nex4up_s6_status_rank(public.nex4up_orders_live.payment_status, public.nex4up_orders_live.fulfilment_status, public.nex4up_orders_live.has_receipt) > 10
        then public.nex4up_orders_live.payment_status
        else excluded.payment_status
      end,
      customer_status = case
        when public._nex4up_s6_status_rank(public.nex4up_orders_live.payment_status, public.nex4up_orders_live.fulfilment_status, public.nex4up_orders_live.has_receipt) > 10
        then public.nex4up_orders_live.customer_status
        else excluded.customer_status
      end,
      order_tab = case
        when public._nex4up_s6_status_rank(public.nex4up_orders_live.payment_status, public.nex4up_orders_live.fulfilment_status, public.nex4up_orders_live.has_receipt) > 10
        then public.nex4up_orders_live.order_tab
        else excluded.order_tab
      end,
      has_receipt = (public.nex4up_orders_live.has_receipt or excluded.has_receipt),
      order_payload = case
        when public._nex4up_s6_status_rank(public.nex4up_orders_live.payment_status, public.nex4up_orders_live.fulfilment_status, public.nex4up_orders_live.has_receipt) > 10
        then (excluded.order_payload || jsonb_build_object(
          'Payment Status', public.nex4up_orders_live.payment_status,
          'Fulfilment Status', public.nex4up_orders_live.fulfilment_status,
          'Receipt Number', coalesce(public.nex4up_orders_live.order_payload->>'Receipt Number', ''),
          'Receipt URL', coalesce(public.nex4up_orders_live.order_payload->>'Receipt URL', ''),
          '_customerStatus', public.nex4up_orders_live.customer_status,
          '_tab', public.nex4up_orders_live.order_tab
        ))
        else excluded.order_payload
      end,
      updated_at = now();

  insert into public.nex4up_notification_outbox (
    event_type, channel, reference_id, idempotency_key, payload, status, created_at, updated_at
  )
  values (
    'order_placed',
    'telegram',
    v_oid,
    'order_placed:' || v_oid,
    jsonb_build_object('orderId', v_oid, 'customerEmail', v_email, 'totalRm', v_total_rm, 'paymentMethod', v_pm, 'items', v_items_summary),
    'pending',
    now(),
    now()
  )
  on conflict (idempotency_key) do nothing;

  return jsonb_build_object(
    'ok', true,
    'success', true,
    'orderId', v_oid,
    'chatToken', v_tok,
    'costRm', v_total_cost,
    'profitRm', v_profit_rm,
    'robuxBackorder', v_backorder_qty,
    'pointsDeducted', v_deduct,
    'newPointsBalance', v_new_pts
  );
end;
$fn$;

-- -----------------------------------------------------------------------------
-- 3a. Private Helper: Admin Paid Side Effects (Loyalty Cashback + Robux FIFO)
-- -----------------------------------------------------------------------------
create or replace function private._nex4up_s7_handle_order_paid_side_effects(
  p_oid text,
  p_cust_email text,
  p_total_rm numeric,
  p_shipping_rm numeric,
  p_robux_qty int,
  p_adm_payload jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public, private
as $fn$
declare
  v_oid text := upper(trim(coalesce(p_oid, '')));
  v_email text := lower(trim(coalesce(p_cust_email, '')));
  v_adm_pl jsonb := coalesce(p_adm_payload, '{}'::jsonb);
  v_cs public.nex4up_customer_state%rowtype;
  v_pr public.nex4up_profiles%rowtype;
  v_cur_pts int := 0;
  v_new_pts int := 0;
  v_life_pts int := 0;
  v_mult numeric := 1.0;
  v_tiers jsonb;
  v_tier jsonb;
  v_net_spent numeric(10,2);
  v_earned_pts int := 0;
  v_rbx_needed int := greatest(0, coalesce(p_robux_qty, 0));
  v_batch record;
  v_take int := 0;
  v_backorder_left int := 0;
begin
  if v_email <> '' and not exists (
    select 1 from public.nex4up_wallet_ledger
    where idempotency_key = 'order_earn:' || v_oid
  ) then
    select * into v_cs from public.nex4up_customer_state where customer_email = v_email for update;
    select * into v_pr from public.nex4up_profiles where lower(email) = v_email limit 1;
    v_cur_pts := greatest(0, coalesce(v_cs.points_balance, v_pr.points_balance_snapshot, 0));

    select greatest(v_cur_pts, coalesce(sum(delta_points), 0))::int
    into v_life_pts
    from public.nex4up_wallet_ledger
    where lower(customer_email) = v_email and delta_points > 0;

    select sc.payload->'loyaltyConfig'->'tiers'
    into v_tiers
    from public.nex4up_storefront_cache sc
    where sc.cache_key = 'store_bootstrap_v1'
    limit 1;

    if jsonb_typeof(v_tiers) = 'array' then
      for v_tier in select value from jsonb_array_elements(v_tiers) loop
        if v_life_pts >= coalesce((v_tier->>'minXp')::int, 0) then
          v_mult := greatest(1.0, coalesce((v_tier->>'multiplier')::numeric, 1.0));
        end if;
      end loop;
    else
      v_mult := case
        when v_life_pts >= 3000 then 1.25
        when v_life_pts >= 1500 then 1.15
        when v_life_pts >= 500 then 1.10
        when v_life_pts >= 100 then 1.05
        else 1.0
      end;
    end if;

    v_net_spent := greatest(0, coalesce(p_total_rm, 0) - coalesce(p_shipping_rm, 0));
    v_earned_pts := greatest(0, floor(v_net_spent * v_mult)::int);
    v_new_pts := v_cur_pts + v_earned_pts;

    if v_earned_pts > 0 then
      insert into public.nex4up_wallet_ledger (
        idempotency_key, customer_email, delta_points, balance_after, reason, reference_id, entry_source, created_at
      )
      values (
        'order_earn:' || v_oid,
        v_email,
        v_earned_pts,
        v_new_pts,
        'Order Cashback Reward (' || v_oid || ')',
        v_oid,
        'live_transaction',
        now()
      )
      on conflict (idempotency_key) do nothing;
    end if;

    insert into public.nex4up_customer_state (customer_email, points_balance, total_spent_rm, updated_at)
    values (v_email, v_new_pts, v_net_spent, now())
    on conflict (customer_email) do update
    set points_balance = v_new_pts,
        total_spent_rm = public.nex4up_customer_state.total_spent_rm + v_net_spent,
        wallet_payload = null,
        loyalty_payload = null,
        updated_at = now();

    update public.nex4up_profiles
    set points_balance_snapshot = v_new_pts,
        updated_at = now()
    where lower(email) = v_email;
  end if;

  if v_rbx_needed > 0 and coalesce(v_adm_pl->>'_robuxAllocated', '') <> 'true' then
    for v_batch in
      select batch_id, robux_remaining
      from public.nex4up_robux_batches
      where robux_remaining > 0
      order by purchased_at asc, batch_id asc
      for update
    loop
      exit when v_rbx_needed <= 0;
      v_take := least(v_rbx_needed, v_batch.robux_remaining);
      update public.nex4up_robux_batches
      set robux_remaining = robux_remaining - v_take,
          updated_at = now()
      where batch_id = v_batch.batch_id;
      v_rbx_needed := v_rbx_needed - v_take;
    end loop;

    v_backorder_left := greatest(0, v_rbx_needed);
    v_adm_pl := v_adm_pl || jsonb_build_object(
      '_robuxAllocated', true,
      'Robux Backorder', v_backorder_left
    );
    update public.nex4up_admin_orders
    set backorder_robux_qty = v_backorder_left
    where upper(order_id) = v_oid;
  end if;

  return jsonb_build_object('admPayload', v_adm_pl);
end;
$fn$;

-- -----------------------------------------------------------------------------
-- 3b. Private Helper: Admin Cancellation / Refund Recovery Side Effects
-- -----------------------------------------------------------------------------
create or replace function private._nex4up_s7_handle_order_cancel_side_effects(
  p_oid text,
  p_cust_email text,
  p_pay_label text,
  p_pts_redeemed int,
  p_items_jsonb jsonb,
  p_adm_payload jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public, private
as $fn$
declare
  v_oid text := upper(trim(coalesce(p_oid, '')));
  v_email text := lower(trim(coalesce(p_cust_email, '')));
  v_pay text := initcap(lower(trim(coalesce(p_pay_label, 'Cancelled'))));
  v_adm_pl jsonb := coalesce(p_adm_payload, '{}'::jsonb);
  v_cs public.nex4up_customer_state%rowtype;
  v_cur_pts int := 0;
  v_new_pts int := 0;
  v_pts_refund int := greatest(0, coalesce(p_pts_redeemed, 0));
  v_pts_earn_rev int := 0;
  v_item jsonb;
begin
  if v_email <> '' then
    select * into v_cs from public.nex4up_customer_state where customer_email = v_email for update;
    v_cur_pts := greatest(0, coalesce(v_cs.points_balance, 0));

    if v_pts_refund > 0 and not exists (
      select 1 from public.nex4up_wallet_ledger where idempotency_key = 'cancel_refund:' || v_oid
    ) then
      v_new_pts := v_cur_pts + v_pts_refund;
      insert into public.nex4up_wallet_ledger (
        idempotency_key, customer_email, delta_points, balance_after, reason, reference_id, entry_source, created_at
      )
      values (
        'cancel_refund:' || v_oid, v_email, v_pts_refund, v_new_pts,
        'Refunded Points from ' || v_pay || ' Order ' || v_oid, v_oid, 'live_transaction', now()
      )
      on conflict (idempotency_key) do nothing;
      v_cur_pts := v_new_pts;
    end if;

    select coalesce(delta_points, 0) into v_pts_earn_rev
    from public.nex4up_wallet_ledger
    where idempotency_key = 'order_earn:' || v_oid
    limit 1;

    if v_pts_earn_rev > 0 and not exists (
      select 1 from public.nex4up_wallet_ledger where idempotency_key = 'cancel_earn_rev:' || v_oid
    ) then
      v_new_pts := greatest(0, v_cur_pts - v_pts_earn_rev);
      insert into public.nex4up_wallet_ledger (
        idempotency_key, customer_email, delta_points, balance_after, reason, reference_id, entry_source, created_at
      )
      values (
        'cancel_earn_rev:' || v_oid, v_email, -(v_cur_pts - v_new_pts), v_new_pts,
        'Reversed Cashback from ' || v_pay || ' Order ' || v_oid, v_oid, 'live_transaction', now()
      )
      on conflict (idempotency_key) do nothing;
      v_cur_pts := v_new_pts;
    end if;

    if v_pts_refund > 0 or v_pts_earn_rev > 0 then
      update public.nex4up_customer_state
      set points_balance = v_cur_pts,
          wallet_payload = null,
          loyalty_payload = null,
          updated_at = now()
      where customer_email = v_email;

      update public.nex4up_profiles
      set points_balance_snapshot = v_cur_pts,
          updated_at = now()
      where lower(email) = v_email;
    end if;
  end if;

  if exists (
    select 1 from public.nex4up_coupon_redemptions
    where upper(order_id) = v_oid and coalesce(status, 'Applied') <> 'Voided'
  ) then
    update public.nex4up_promo_codes pc
    set used_count = greatest(0, pc.used_count - 1),
        updated_at = now()
    from public.nex4up_coupon_redemptions cr
    where upper(cr.order_id) = v_oid
      and coalesce(cr.status, 'Applied') <> 'Voided'
      and upper(pc.code) = upper(cr.coupon_code);

    update public.nex4up_coupon_redemptions
    set status = 'Voided'
    where upper(order_id) = v_oid
      and coalesce(status, 'Applied') <> 'Voided';
  end if;

  update public.nex4up_reward_vouchers
  set status = 'active', used_order_id = '', used_at = null, updated_at = now()
  where upper(used_order_id) = v_oid and status = 'used';

  update public.nex4up_sales_commissions
  set status = 'reversed', updated_at = now()
  where upper(order_id) = v_oid and status <> 'reversed';

  if jsonb_typeof(p_items_jsonb) = 'array' and coalesce(v_adm_pl->>'_stockRestored', '') <> 'true' then
    for v_item in select value from jsonb_array_elements(p_items_jsonb) loop
      update public.nex4up_products
      set quantity = quantity + greatest(1, coalesce((v_item->>'quantity')::int, 1)),
          updated_at = now()
      where id::text = trim(coalesce(v_item->>'id', ''));
    end loop;
    v_adm_pl := v_adm_pl || jsonb_build_object('_stockRestored', true);
  end if;

  return jsonb_build_object('admPayload', v_adm_pl);
end;
$fn$;

-- -----------------------------------------------------------------------------
-- 3c. Upgraded Admin Order Status Mutation (~100 ms)
-- -----------------------------------------------------------------------------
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
set search_path = public, private
as $fn$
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
  v_cust_email text := '';
  v_is_reject boolean := false;
  v_mut_ts bigint := (extract(epoch from now()) * 1000)::bigint;
  v_side_res jsonb;
begin
  if not public._nex4up_s4_is_valid_admin(p_admin_token) then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_admin_token', 'message', 'Admin session expired. Please refresh.');
  end if;

  if v_oid = '' then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_order_id', 'message', 'Missing Order ID.');
  end if;

  select * into v_adm from public.nex4up_admin_orders where upper(order_id) = v_oid for update;
  select * into v_live from public.nex4up_orders_live where upper(order_id) = v_oid for update;

  if v_adm.order_id is null and v_live.order_id is null then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'order_not_found', 'message', 'Order not found in Supabase: ' || v_oid);
  end if;

  v_cust_email := lower(trim(coalesce(nullif(v_adm.customer_email, ''), v_live.customer_email, '')));

  select coalesce(nullif(drive_url, ''), '') into v_drive_url
  from public.nex4up_temp_receipts
  where upper(order_id) = v_oid
  limit 1;

  v_adm_payload := coalesce(v_adm.order_payload, v_live.order_payload, '{}'::jsonb);
  v_live_payload := (coalesce(v_live.order_payload, v_adm.order_payload, '{}'::jsonb))
    - 'Cost (RM)' - 'Total Cost (RM)' - 'Profit' - 'Admin Notes' - 'Phone';

  if v_drive_url <> '' and coalesce(v_adm_payload->>'Receipt URL', '') like 'data:%' then
    v_adm_payload := jsonb_set(v_adm_payload, '{Receipt URL}', to_jsonb(v_drive_url)) - '_receiptTempInSupabase';
  end if;
  if v_drive_url <> '' and coalesce(v_live_payload->>'Receipt URL', '') like 'data:%' then
    v_live_payload := jsonb_set(v_live_payload, '{Receipt URL}', to_jsonb(v_drive_url)) - '_receiptTempInSupabase';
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
      'Payment Status', 'Awaiting Payment', 'Receipt Number', '', 'Receipt URL', '',
      '_rejectionReason', v_reason, '_customerStatus', 'Awaiting Payment', '_tab', 'To Pay', '_sbConfirmedAt', v_mut_ts
    );
    v_live_payload := v_live_payload || jsonb_build_object(
      'Payment Status', 'Awaiting Payment', 'Receipt Number', '', 'Receipt URL', '',
      '_rejectionReason', v_reason, '_customerStatus', 'Awaiting Payment', '_tab', 'To Pay', '_sbConfirmedAt', v_mut_ts
    );
    update public.nex4up_temp_receipts set temp_data_url = null, updated_at = now() where upper(order_id) = v_oid;
  else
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
      'Payment Status', v_target_pay, 'Fulfilment Status', v_target_ful,
      '_customerStatus', v_cust_status, '_tab', v_order_tab, '_sbConfirmedAt', v_mut_ts
    );
    v_live_payload := v_live_payload || jsonb_build_object(
      'Payment Status', v_target_pay, 'Fulfilment Status', v_target_ful,
      '_customerStatus', v_cust_status, '_tab', v_order_tab, '_sbConfirmedAt', v_mut_ts
    );

    if lower(trim(v_target_pay)) in ('paid', 'cancelled', 'refunded') and v_drive_url <> '' then
      update public.nex4up_temp_receipts
      set temp_data_url = null, archived_to_drive = true, updated_at = now()
      where upper(order_id) = v_oid;
    end if;
  end if;

  if lower(trim(v_target_pay)) = 'paid' then
    v_side_res := private._nex4up_s7_handle_order_paid_side_effects(
      v_oid,
      v_cust_email,
      coalesce(v_adm.total_rm, v_live.total_rm, 0),
      coalesce(v_adm.shipping_fee_rm, 0),
      coalesce(v_adm.robux_qty, 0),
      v_adm_payload
    );
    v_adm_payload := coalesce(v_side_res->'admPayload', v_adm_payload);
  elsif lower(trim(v_target_pay)) in ('cancelled', 'refunded') then
    v_side_res := private._nex4up_s7_handle_order_cancel_side_effects(
      v_oid,
      v_cust_email,
      v_target_pay,
      coalesce(v_adm.points_redeemed, 0),
      coalesce(v_adm.items_jsonb, '[]'::jsonb),
      v_adm_payload
    );
    v_adm_payload := coalesce(v_side_res->'admPayload', v_adm_payload);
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

  if v_cust_email <> '' then
    select coalesce(chat_token, '') into v_cust_token
    from public.nex4up_chat_threads
    where email = v_cust_email
    limit 1;

    insert into public.nex4up_notifications_live (
      notif_id, customer_email, notif_type, category, title, message, target_tab, is_read, created_at
    )
    values (
      'NTF-' || v_oid || '-' || v_mut_ts::text,
      v_cust_email,
      'ORDER_STATUS',
      'orders',
      'Order ' || v_oid || ' Updated',
      'Status updated to: ' || coalesce(nullif(v_cust_status, ''), v_target_pay),
      'account',
      false,
      now()
    )
    on conflict (notif_id) do nothing;

    insert into public.nex4up_notification_outbox (
      event_type, channel, reference_id, idempotency_key, payload, status, created_at, updated_at
    )
    values (
      'order_status_changed',
      'email',
      v_oid,
      'order_status:' || v_oid || ':' || lower(trim(v_target_pay)) || ':' || lower(trim(v_target_ful)),
      jsonb_build_object('orderId', v_oid, 'customerEmail', v_cust_email, 'paymentStatus', v_target_pay, 'fulfilmentStatus', v_target_ful, 'customerStatus', v_cust_status),
      'pending',
      now(),
      now()
    )
    on conflict (idempotency_key) do nothing;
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
$fn$;

-- -----------------------------------------------------------------------------
-- 4. Admin Order Requirements Reader (~50 ms)
-- -----------------------------------------------------------------------------
create or replace function public.nex4up_s7_admin_get_order_requirements(
  p_admin_token text,
  p_order_id text
)
returns jsonb
language plpgsql
security definer
set search_path = public, private
as $fn$
declare
  v_oid text := upper(trim(coalesce(p_order_id, '')));
  v_adm public.nex4up_admin_orders%rowtype;
  v_pl jsonb;
  v_items jsonb := '[]'::jsonb;
  v_legacy jsonb := '[]'::jsonb;
  v_pair record;
begin
  if not public._nex4up_s4_is_valid_admin(p_admin_token) then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_admin_token', 'message', 'Unauthorized');
  end if;

  if v_oid = '' then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'missing_order_id');
  end if;

  select * into v_adm
  from public.nex4up_admin_orders
  where upper(order_id) = v_oid
  limit 1;

  if v_adm.order_id is null then
    return jsonb_build_object('ok', true, 'success', false, 'found', false, 'items', '[]'::jsonb, 'legacyFields', '[]'::jsonb);
  end if;

  v_pl := coalesce(v_adm.order_payload, '{}'::jsonb);
  if jsonb_typeof(v_pl->'_requirements') = 'array' and jsonb_array_length(v_pl->'_requirements') > 0 then
    v_items := v_pl->'_requirements';
  end if;

  for v_pair in
    select k, trim(coalesce(v_pl->>k, '')) as val
    from unnest(array[
      'Roblox Username', 'Roblox Nickname',
      'ML User ID', 'ML Zone ID',
      'PUBG User ID', 'PUBG Nickname',
      'Other Account ID'
    ]) as k
  loop
    if v_pair.val <> '' then
      v_legacy := v_legacy || jsonb_build_object('fieldLabel', v_pair.k, 'submittedValue', v_pair.val);
    end if;
  end loop;

  return jsonb_build_object(
    'ok', true,
    'success', (jsonb_array_length(v_items) > 0 or jsonb_array_length(v_legacy) > 0),
    'found', true,
    'orderId', v_adm.order_id,
    'items', v_items,
    'legacyFields', v_legacy
  );
end;
$fn$;

-- -----------------------------------------------------------------------------
-- 5. Admin Gift Code List Reader (~50 ms)
-- -----------------------------------------------------------------------------
create or replace function public.nex4up_s7_admin_get_gift_codes_for_order(
  p_admin_token text,
  p_order_id text
)
returns jsonb
language plpgsql
security definer
set search_path = public, private
as $fn$
declare
  v_oid text := upper(trim(coalesce(p_order_id, '')));
  v_codes jsonb := '[]'::jsonb;
begin
  if not public._nex4up_s4_is_valid_admin(p_admin_token) then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_admin_token');
  end if;

  if v_oid = '' then
    return jsonb_build_object('ok', true, 'success', true, 'giftCodes', '[]'::jsonb);
  end if;

  select coalesce(
    jsonb_agg(
      jsonb_build_object(
        'Product ID', product_id::text,
        'Redemption Code', code_value,
        'Status', case when status = 'assigned' then 'Sent' else initcap(status) end,
        'Assigned At', coalesce(to_char(assigned_at at time zone 'Asia/Kuala_Lumpur', 'YYYY-MM-DD HH24:MI:SS'), '')
      )
      order by assigned_at asc nulls last, id asc
    ),
    '[]'::jsonb
  )
  into v_codes
  from public.nex4up_gift_codes
  where upper(assigned_order_id) = v_oid
    and status = 'assigned';

  return jsonb_build_object(
    'ok', true,
    'success', true,
    'orderId', v_oid,
    'giftCodes', v_codes
  );
end;
$fn$;

-- -----------------------------------------------------------------------------
-- 6. Admin Atomic Gift Code Assignment + Customer Live Notification RPC
-- -----------------------------------------------------------------------------
create or replace function public.nex4up_s7_admin_assign_gift_code(
  p_admin_token text,
  p_order_id text,
  p_product_id text,
  p_code_value text,
  p_code_index int default 0
)
returns jsonb
language plpgsql
security definer
set search_path = public, private
as $fn$
declare
  v_oid text := upper(trim(coalesce(p_order_id, '')));
  v_pid text := trim(coalesce(p_product_id, ''));
  v_pid_num bigint;
  v_code text := trim(coalesce(p_code_value, ''));
  v_idx int := greatest(0, coalesce(p_code_index, 0));
  v_adm public.nex4up_admin_orders%rowtype;
  v_live public.nex4up_orders_live%rowtype;
  v_cust_email text := '';
  v_src_key text;
  v_codes jsonb;
  v_conflict_oid text := '';
begin
  if not public._nex4up_s4_is_valid_admin(p_admin_token) then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_admin_token', 'message', 'Admin session expired.');
  end if;

  if v_oid = '' or v_pid = '' or v_pid !~ '^[0-9]+$' or v_code = '' then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_args', 'message', 'Order ID, numeric Product ID, and Redemption Code are required.');
  end if;

  v_pid_num := v_pid::bigint;

  select * into v_adm from public.nex4up_admin_orders where upper(order_id) = v_oid for update;
  select * into v_live from public.nex4up_orders_live where upper(order_id) = v_oid for update;

  if v_adm.order_id is null and v_live.order_id is null then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'order_not_found', 'message', 'Order not found.');
  end if;

  select upper(assigned_order_id) into v_conflict_oid
  from public.nex4up_gift_codes
  where product_id = v_pid_num
    and md5(trim(code_value)) = md5(trim(v_code))
    and status = 'assigned'
    and upper(coalesce(assigned_order_id, '')) <> ''
    and upper(assigned_order_id) <> v_oid
  limit 1;

  if coalesce(v_conflict_oid, '') <> '' then
    return jsonb_build_object(
      'ok', false,
      'success', false,
      'error', 'duplicate_code',
      'message', 'This code was already assigned to order ' || v_conflict_oid || '.'
    );
  end if;

  v_cust_email := lower(trim(coalesce(nullif(v_adm.customer_email, ''), v_live.customer_email, '')));
  v_src_key := 'live:' || v_oid || ':' || v_pid || ':' || v_idx::text;

  update public.nex4up_gift_codes
  set status = 'assigned',
      assigned_order_id = v_oid,
      assigned_email = v_cust_email,
      assigned_at = now()
  where product_id = v_pid_num
    and md5(trim(code_value)) = md5(trim(v_code))
    and status in ('available', 'assigned')
    and (coalesce(assigned_order_id, '') = '' or upper(assigned_order_id) = v_oid);

  if not found then
    insert into public.nex4up_gift_codes (
      source_code_key, source_sheet_row, product_id, code_value, status,
      assigned_order_id, assigned_email, assigned_at, created_at
    )
    values (
      v_src_key, null, v_pid_num, v_code, 'assigned',
      v_oid, v_cust_email, now(), now()
    )
    on conflict (source_code_key) do update
    set code_value = excluded.code_value,
        status = 'assigned',
        assigned_order_id = v_oid,
        assigned_email = v_cust_email,
        assigned_at = now();
  end if;

  select coalesce(
    jsonb_agg(
      jsonb_build_object('Product ID', product_id::text, 'Redemption Code', code_value, 'Status', 'Sent')
      order by assigned_at asc nulls last, id asc
    ),
    '[]'::jsonb
  )
  into v_codes
  from public.nex4up_gift_codes
  where upper(assigned_order_id) = v_oid and status = 'assigned';

  if v_adm.order_id is not null then
    update public.nex4up_admin_orders
    set order_payload = coalesce(order_payload, '{}'::jsonb) || jsonb_build_object('_assignedGiftCodes', v_codes),
        updated_at = now()
    where order_id = v_adm.order_id;
  end if;

  if v_live.order_id is not null then
    update public.nex4up_orders_live
    set order_payload = coalesce(order_payload, '{}'::jsonb) || jsonb_build_object('_assignedGiftCodes', v_codes),
        updated_at = now()
    where order_id = v_live.order_id;
  end if;

  if v_cust_email <> '' then
    insert into public.nex4up_notifications_live (
      notif_id, customer_email, notif_type, category, title, message, target_tab, is_read, created_at
    )
    values (
      'GIFT-' || v_oid || '-' || v_pid || '-' || v_idx::text,
      v_cust_email,
      'GIFT_CODE',
      'orders',
      'Gift Code Ready (' || v_oid || ')',
      'Your digital redemption code for order ' || v_oid || ' has been assigned!',
      'account',
      false,
      now()
    )
    on conflict (notif_id) do update
    set is_read = false,
        created_at = now();

    insert into public.nex4up_notification_outbox (
      event_type, channel, reference_id, idempotency_key, payload, status, created_at, updated_at
    )
    values (
      'gift_code_sent',
      'email',
      v_oid,
      'gift:' || v_src_key || ':' || md5(v_code),
      jsonb_build_object('orderId', v_oid, 'productId', v_pid_num, 'customerEmail', v_cust_email),
      'pending',
      now(),
      now()
    )
    on conflict (idempotency_key) do nothing;
  end if;

  return jsonb_build_object(
    'ok', true,
    'success', true,
    'orderId', v_oid,
    'message', 'Code assigned successfully!'
  );
end;
$fn$;

-- -----------------------------------------------------------------------------
-- 7. Admin Auto-Expire Unpaid Orders (> N hours, no uploaded receipt)
-- -----------------------------------------------------------------------------
create or replace function public.nex4up_s7_admin_auto_expire_unpaid_orders(
  p_admin_token text,
  p_older_than_hours int default 24
)
returns jsonb
language plpgsql
security definer
set search_path = public, private
as $fn$
declare
  v_hrs int := greatest(1, least(coalesce(p_older_than_hours, 24), 720));
  v_cand record;
  v_expired_ids text[] := array[]::text[];
  v_upd jsonb;
begin
  if not public._nex4up_s4_is_valid_admin(p_admin_token) then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_admin_token', 'message', 'Admin session expired.');
  end if;

  for v_cand in
    select order_id
    from public.nex4up_admin_orders
    where lower(trim(coalesce(payment_status, ''))) in ('', 'awaiting payment', 'pending')
      and coalesce(has_receipt, false) = false
      and coalesce(order_payload->>'Receipt URL', '') = ''
      and coalesce(order_payload->>'Receipt Number', '') = ''
      and created_at < now() - make_interval(hours => v_hrs)
    order by created_at asc
    limit 200
  loop
    v_upd := public.nex4up_s6_admin_update_order_status(
      p_admin_token,
      v_cand.order_id,
      'Cancelled',
      'Cancelled',
      null,
      null,
      null
    );
    if coalesce((v_upd->>'success')::boolean, false) then
      v_expired_ids := array_append(v_expired_ids, v_cand.order_id);
    end if;
  end loop;

  return jsonb_build_object(
    'ok', true,
    'success', true,
    'expiredCount', coalesce(array_length(v_expired_ids, 1), 0),
    'expiredOrderIds', to_jsonb(v_expired_ids),
    'message', 'Expired ' || coalesce(array_length(v_expired_ids, 1), 0) || ' unpaid order(s) older than ' || v_hrs || 'h.'
  );
end;
$fn$;

-- -----------------------------------------------------------------------------
-- 8. Explicit Grants, Revocations & Schema Reload
-- -----------------------------------------------------------------------------
revoke all on function private._nex4up_s7_apply_order_promo_and_points(text, text, text, numeric, int, text, numeric, numeric) from public, anon, authenticated;
grant execute on function private._nex4up_s7_apply_order_promo_and_points(text, text, text, numeric, int, text, numeric, numeric) to service_role;

revoke all on function private._nex4up_s7_handle_order_paid_side_effects(text, text, numeric, numeric, int, jsonb) from public, anon, authenticated;
grant execute on function private._nex4up_s7_handle_order_paid_side_effects(text, text, numeric, numeric, int, jsonb) to service_role;

revoke all on function private._nex4up_s7_handle_order_cancel_side_effects(text, text, text, int, jsonb, jsonb) from public, anon, authenticated;
grant execute on function private._nex4up_s7_handle_order_cancel_side_effects(text, text, text, int, jsonb, jsonb) to service_role;

grant execute on function public.nex4up_s7_get_robux_stock_for_checkout(int) to anon, authenticated, service_role;
grant execute on function public.nex4up_s7_place_order_atomic(jsonb, text) to anon, authenticated, service_role;
grant execute on function public.nex4up_s6_admin_update_order_status(text, text, text, text, text, text, text) to anon, authenticated, service_role;
grant execute on function public.nex4up_s7_admin_get_order_requirements(text, text) to anon, authenticated, service_role;
grant execute on function public.nex4up_s7_admin_get_gift_codes_for_order(text, text) to anon, authenticated, service_role;
grant execute on function public.nex4up_s7_admin_assign_gift_code(text, text, text, text, int) to anon, authenticated, service_role;
grant execute on function public.nex4up_s7_admin_auto_expire_unpaid_orders(text, int) to anon, authenticated, service_role;

notify pgrst, 'reload schema';

select jsonb_build_object(
  'status', 'stage7_s4_checkout_fulfilment_applied',
  's4_rpcs_count', (
    select count(*) from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and p.proname in (
        'nex4up_s7_get_robux_stock_for_checkout',
        'nex4up_s7_place_order_atomic',
        'nex4up_s6_admin_update_order_status',
        'nex4up_s7_admin_get_order_requirements',
        'nex4up_s7_admin_get_gift_codes_for_order',
        'nex4up_s7_admin_assign_gift_code',
        'nex4up_s7_admin_auto_expire_unpaid_orders'
      )
  ),
  'robux_batches_rows', (select count(*) from public.nex4up_robux_batches),
  'robux_stock_check', public.nex4up_s7_get_robux_stock_for_checkout(100),
  'gift_codes_rows', (select count(*) from public.nex4up_gift_codes)
) as verification_summary;
