-- =============================================================================
-- NEX4UP Stage 3: Transactional Wallet, Vouchers, Promo Codes, Reviews & Order Actions
-- Target Project: sgmyphflffpeqjmivfwq (Production)
-- Date: 2026-12-15
-- RPCs Added:
--   1. public.nex4up_s7_get_wallet_and_loyalty
--   2. public.nex4up_s7_redeem_points_for_voucher
--   3. public.nex4up_s7_redeem_profile_frame
--   4. public.nex4up_s7_validate_promo_code
--   5. public.nex4up_s7_get_pending_welcome_coupon
--   6. public.nex4up_s7_mark_order_received
--   7. public.nex4up_s7_cancel_unpaid_order
--   8. public.nex4up_s7_submit_review_with_reward
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 1. Wallet, Vouchers, Ledger & 5-Tier Loyalty Status RPC
-- -----------------------------------------------------------------------------
create or replace function public.nex4up_s7_get_wallet_and_loyalty(
  p_email text,
  p_chat_token text
)
returns jsonb
language plpgsql
security definer
set search_path = public, private
as $fn$
declare
  v_email text := lower(trim(coalesce(p_email, '')));
  v_tok text := trim(coalesce(p_chat_token, ''));
  v_cs public.nex4up_customer_state%rowtype;
  v_pr public.nex4up_profiles%rowtype;
  v_pts int := 0;
  v_pos_sum int := 0;
  v_prev_life int := 0;
  v_lifetime int := 0;
  v_cname text := '';
  v_rbx text := '';
  v_tiers jsonb;
  v_cur_tier jsonb;
  v_tier jsonb;
  v_silver_min int := 500;
  v_diamond_min int := 3000;
  v_unlocked_arr text[] := array['frame_default']::text[];
  v_unlocked_json jsonb := '["frame_default"]'::jsonb;
  v_vouchers jsonb := '[]'::jsonb;
  v_ledger jsonb := '[]'::jsonb;
  v_wallet_obj jsonb;
  v_loyalty_obj jsonb;
  v_rewards jsonb := jsonb_build_array(
    jsonb_build_object('pointsCost', 100, 'rmValue', 1, 'label', 'RM 1.00 Store Voucher'),
    jsonb_build_object('pointsCost', 500, 'rmValue', 5, 'label', 'RM 5.00 Store Voucher'),
    jsonb_build_object('pointsCost', 1000, 'rmValue', 10, 'label', 'RM 10.00 Store Voucher')
  );
begin
  if v_email = '' or v_tok = '' or not exists (
    select 1 from public.nex4up_chat_threads
    where email = v_email and chat_token = v_tok and is_registered = true
  ) then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_token', 'message', 'Please sign in again to load your wallet & rewards.');
  end if;

  select * into v_cs from public.nex4up_customer_state where customer_email = v_email limit 1;
  select * into v_pr from public.nex4up_profiles where lower(email) = v_email limit 1;

  v_cname := lower(trim(coalesce(nullif(v_cs.name, ''), v_pr.display_name, '')));
  v_rbx := lower(trim(coalesce(v_pr.roblox_username, v_cs.gamer_profile->>'robloxUsername', v_cs.gaming_accounts->>'robloxUsername', '')));

  v_pts := greatest(0, coalesce(v_cs.points_balance, v_pr.points_balance_snapshot, 0));

  select coalesce(sum(delta_points), 0)::int
  into v_pos_sum
  from public.nex4up_wallet_ledger
  where lower(customer_email) = v_email
    and delta_points > 0;

  if coalesce(v_cs.loyalty_payload->>'lifetimeEarnedPoints', '') ~ '^[0-9]+$' then
    v_prev_life := (v_cs.loyalty_payload->>'lifetimeEarnedPoints')::int;
  end if;
  v_lifetime := greatest(v_pts, v_pos_sum, v_prev_life);

  select sc.payload->'loyaltyConfig'->'tiers'
  into v_tiers
  from public.nex4up_storefront_cache sc
  where sc.cache_key = 'store_bootstrap_v1'
  limit 1;

  if v_tiers is null or jsonb_typeof(v_tiers) <> 'array' or jsonb_array_length(v_tiers) <> 5 then
    v_tiers := jsonb_build_array(
      jsonb_build_object('key', 'starter', 'label', 'Starter', 'minXp', 0, 'multiplier', 1.0, 'frameId', 'frame_default', 'perk', '100 Pts = RM 1.00 Store Credit + Default Frame', 'color', '#91A0B5', 'icon', 'fa-seedling'),
      jsonb_build_object('key', 'bronze', 'label', 'Bronze', 'minXp', 100, 'multiplier', 1.05, 'frameId', 'frame_neon', 'perk', '+5% Bonus Points on Verified Orders + Bronze Badge', 'color', '#cd7f32', 'icon', 'fa-shield-alt'),
      jsonb_build_object('key', 'silver', 'label', 'Silver', 'minXp', 500, 'multiplier', 1.10, 'frameId', 'frame_premium', 'perk', '+10% Bonus Points + Premium Frame Milestone', 'color', '#cbd5e1', 'icon', 'fa-medal'),
      jsonb_build_object('key', 'gold', 'label', 'Gold', 'minXp', 1500, 'multiplier', 1.15, 'frameId', 'frame_galaxy', 'perk', '+15% Bonus Points + Priority Queue Support', 'color', '#E8C568', 'icon', 'fa-crown'),
      jsonb_build_object('key', 'diamond', 'label', 'Diamond', 'minXp', 3000, 'multiplier', 1.25, 'frameId', 'frame_vip', 'perk', '+25% Bonus Points + Exclusive VIP Mythic Frame', 'color', '#56B9E9', 'icon', 'fa-gem')
    );
  end if;

  v_cur_tier := v_tiers->0;
  for v_tier in select value from jsonb_array_elements(v_tiers) loop
    if v_lifetime >= coalesce((v_tier->>'minXp')::int, 0) then
      v_cur_tier := v_tier;
    end if;
    if lower(coalesce(v_tier->>'key', '')) = 'silver' then
      v_silver_min := coalesce((v_tier->>'minXp')::int, 500);
    elsif lower(coalesce(v_tier->>'key', '')) = 'diamond' then
      v_diamond_min := coalesce((v_tier->>'minXp')::int, 3000);
    end if;
  end loop;

  select coalesce(array_agg(distinct f_id), array['frame_default']::text[])
  into v_unlocked_arr
  from (
    select 'frame_default'::text as f_id
    union all
    select trim(x.val)
    from jsonb_array_elements_text(
      case when jsonb_typeof(v_cs.unlocked_frames) = 'array' then v_cs.unlocked_frames else '[]'::jsonb end
    ) as x(val)
    where trim(x.val) <> ''
    union all
    select trim(u.val)
    from unnest(coalesce(v_pr.unlocked_frames, array[]::text[])) as u(val)
    where trim(u.val) <> ''
    union all
    select 'frame_premium'::text where v_lifetime >= v_silver_min
    union all
    select 'frame_vip'::text where v_lifetime >= v_diamond_min
  ) merged;

  v_unlocked_json := to_jsonb(v_unlocked_arr);

  select coalesce(
    jsonb_agg(
      jsonb_build_object(
        'code', sub.v_code,
        'discountType', sub.d_type,
        'discountValue', sub.d_val,
        'minOrder', sub.min_ord,
        'expiryDate', sub.exp_str,
        'tag', sub.tag,
        'description', sub.descr
      )
      order by sub.sort_prio asc, sub.v_code asc
    ),
    '[]'::jsonb
  )
  into v_vouchers
  from (
    select
      upper(rv.voucher_code) as v_code,
      'fixed'::text as d_type,
      rv.rm_value as d_val,
      rv.rm_value as min_ord,
      coalesce(to_char(rv.expires_at at time zone 'Asia/Kuala_Lumpur', 'YYYY-MM-DD'), '') as exp_str,
      'REWARD'::text as tag,
      ('NEX Points Reward (RM ' || trim(to_char(rv.rm_value, '999990.00')) || ' Off)')::text as descr,
      1 as sort_prio
    from public.nex4up_reward_vouchers rv
    where lower(rv.customer_email) = v_email
      and rv.status = 'active'
      and (rv.expires_at is null or rv.expires_at >= now())

    union all

    select
      upper(pc.code) as v_code,
      case when lower(pc.discount_type) = 'percentage' then 'percent' else 'fixed' end as d_type,
      pc.discount_value as d_val,
      pc.min_order_rm as min_ord,
      coalesce(to_char(pc.expires_at at time zone 'Asia/Kuala_Lumpur', 'YYYY-MM-DD'), '') as exp_str,
      case when lower(coalesce(pc.audience_type, '')) = 'specific_users' then 'PERSONAL' else 'PROMO' end as tag,
      ('Discount ' || case when lower(pc.discount_type) = 'percentage' then trim(to_char(pc.discount_value, '999990')) || '%' else 'RM ' || trim(to_char(pc.discount_value, '999990.00')) end)::text as descr,
      2 as sort_prio
    from public.nex4up_promo_codes pc
    where pc.is_active = true
      and (pc.expires_at is null or pc.expires_at >= now())
      and pc.usage_limit > 0
      and pc.used_count < pc.usage_limit
      and not exists (
        select 1 from public.nex4up_reward_vouchers rv2
        where upper(rv2.voucher_code) = upper(pc.code)
      )
      and (
        lower(coalesce(pc.audience_type, 'all')) in ('all', 'everyone', '')
        or exists (
          select 1
          from jsonb_array_elements_text(
            case when jsonb_typeof(pc.allowed_users) = 'array' then pc.allowed_users else '[]'::jsonb end
          ) as au(val)
          where lower(trim(ltrim(au.val, '@'))) in (v_email, v_cname, v_rbx)
            and lower(trim(ltrim(au.val, '@'))) <> ''
        )
      )
      and (
        pc.max_per_customer <= 0
        or (
          select count(*) from public.nex4up_coupon_redemptions cr
          where upper(cr.coupon_code) = upper(pc.code)
            and lower(cr.customer_email) = v_email
            and coalesce(cr.status, 'Applied') <> 'Voided'
        ) < pc.max_per_customer
      )
  ) sub;

  select coalesce(
    jsonb_agg(
      jsonb_build_object(
        'pointsChange', l.delta_points,
        'balanceAfter', l.balance_after,
        'reason', l.reason,
        'orderId', l.reference_id,
        'date', to_char(l.created_at at time zone 'Asia/Kuala_Lumpur', 'YYYY-MM-DD HH24:MI'),
        'entrySource', l.entry_source
      )
      order by l.created_at desc, l.id desc
    ),
    '[]'::jsonb
  )
  into v_ledger
  from (
    select id, delta_points, balance_after, reason, reference_id, entry_source, created_at
    from public.nex4up_wallet_ledger
    where lower(customer_email) = v_email
    order by created_at desc, id desc
    limit 60
  ) l;

  v_wallet_obj := jsonb_build_object(
    'success', true,
    'pointsBalance', v_pts,
    'rmEquivalent', round((v_pts * 0.01)::numeric, 2),
    'vouchers', v_vouchers,
    'ledger', v_ledger
  );

  v_loyalty_obj := jsonb_build_object(
    'success', true,
    'pointsBalance', v_pts,
    'rmEquivalent', round((v_pts * 0.01)::numeric, 2),
    'lifetimeEarnedPoints', v_lifetime,
    'currentTier', v_cur_tier,
    'tiers', v_tiers,
    'unlockedFrames', v_unlocked_json,
    'rewardOptions', v_rewards
  );

  insert into public.nex4up_customer_state (
    customer_email, points_balance, unlocked_frames, wallet_payload, loyalty_payload, updated_at
  )
  values (
    v_email, v_pts, v_unlocked_json, v_wallet_obj, v_loyalty_obj, now()
  )
  on conflict (customer_email) do update
  set unlocked_frames = v_unlocked_json,
      wallet_payload = v_wallet_obj,
      loyalty_payload = v_loyalty_obj,
      updated_at = now();

  update public.nex4up_profiles
  set unlocked_frames = v_unlocked_arr,
      points_balance_snapshot = v_pts,
      updated_at = now()
  where lower(email) = v_email;

  return jsonb_build_object(
    'ok', true,
    'success', true,
    'pointsBalance', v_pts,
    'rmEquivalent', round((v_pts * 0.01)::numeric, 2),
    'lifetimeEarnedPoints', v_lifetime,
    'currentTier', v_cur_tier,
    'tiers', v_tiers,
    'unlockedFrames', v_unlocked_json,
    'rewardOptions', v_rewards,
    'vouchers', v_vouchers,
    'ledger', v_ledger,
    'wallet', v_wallet_obj,
    'loyalty', v_loyalty_obj
  );
end;
$fn$;

-- -----------------------------------------------------------------------------
-- 2. Atomic Points -> RM Reward Voucher Redemption RPC
-- -----------------------------------------------------------------------------
create or replace function public.nex4up_s7_redeem_points_for_voucher(
  p_email text,
  p_chat_token text,
  p_points_cost int,
  p_idempotency_key text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, private
as $fn$
declare
  v_email text := lower(trim(coalesce(p_email, '')));
  v_tok text := trim(coalesce(p_chat_token, ''));
  v_cost int := coalesce(p_points_cost, 0);
  v_idem text := left(trim(coalesce(p_idempotency_key, '')), 120);
  v_rl jsonb;
  v_cs public.nex4up_customer_state%rowtype;
  v_pr public.nex4up_profiles%rowtype;
  v_existing public.nex4up_reward_vouchers%rowtype;
  v_cur_pts int := 0;
  v_new_pts int := 0;
  v_rm numeric(10,2);
  v_code text;
  v_exp timestamptz := now() + interval '90 days';
  v_ledger_key text;
begin
  if v_email = '' or v_tok = '' or not exists (
    select 1 from public.nex4up_chat_threads
    where email = v_email and chat_token = v_tok and is_registered = true
  ) then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_token', 'message', 'Unauthorized: please sign in again to redeem points.');
  end if;

  if v_cost not in (100, 500, 1000) then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_tier', 'message', 'Select a valid reward tier (100, 500, or 1,000 Points).');
  end if;

  v_rl := private._nex4up_s7_check_rate_limit('s7_redeem_voucher:' || v_email, 'fail', 15, 300);
  if coalesce((v_rl->>'allowed')::boolean, true) = false then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'rate_limited', 'message', 'Too many voucher requests. Please wait a few minutes.');
  end if;

  if v_idem <> '' then
    select * into v_existing
    from public.nex4up_reward_vouchers
    where idempotency_key = v_idem
    limit 1;

    if v_existing.voucher_code is not null then
      select points_balance into v_cur_pts from public.nex4up_customer_state where customer_email = v_email;
      return jsonb_build_object(
        'ok', true,
        'success', true,
        'idempotentReplay', true,
        'code', v_existing.voucher_code,
        'discountValue', v_existing.rm_value,
        'pointsCost', v_existing.points_cost,
        'newPointsBalance', coalesce(v_cur_pts, 0),
        'expiryDate', coalesce(to_char(v_existing.expires_at at time zone 'Asia/Kuala_Lumpur', 'YYYY-MM-DD'), ''),
        'message', 'Redeemed! Your RM ' || trim(to_char(v_existing.rm_value, '999990.00')) || ' voucher code is ' || v_existing.voucher_code
      );
    end if;
  end if;

  select * into v_cs
  from public.nex4up_customer_state
  where customer_email = v_email
  for update;

  if v_cs.customer_email is null then
    select * into v_pr from public.nex4up_profiles where lower(email) = v_email limit 1;
    insert into public.nex4up_customer_state (customer_email, points_balance, name, updated_at)
    values (v_email, greatest(0, coalesce(v_pr.points_balance_snapshot, 0)), coalesce(v_pr.display_name, ''), now())
    on conflict (customer_email) do nothing;

    select * into v_cs from public.nex4up_customer_state where customer_email = v_email for update;
  end if;

  v_cur_pts := greatest(0, coalesce(v_cs.points_balance, 0));
  if v_cur_pts < v_cost then
    return jsonb_build_object(
      'ok', false,
      'success', false,
      'error', 'insufficient_points',
      'message', 'Insufficient NEX Points (need ' || v_cost || ' Pts, available ' || v_cur_pts || ' Pts).'
    );
  end if;

  v_new_pts := v_cur_pts - v_cost;
  v_rm := (v_cost::numeric / 100.0)::numeric(10,2);
  v_code := 'NXR' || (v_cost / 100)::text || '-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 6));
  v_ledger_key := coalesce(nullif(v_idem, ''), 'voucher:' || v_code);

  insert into public.nex4up_wallet_ledger (
    idempotency_key, customer_email, delta_points, balance_after, reason, reference_id, entry_source, created_at
  )
  values (
    v_ledger_key,
    v_email,
    -v_cost,
    v_new_pts,
    'Redeemed RM ' || trim(to_char(v_rm, '999990.00')) || ' Reward Voucher (' || v_code || ')',
    v_code,
    'live_transaction',
    now()
  );

  insert into public.nex4up_reward_vouchers (
    voucher_code, customer_email, points_cost, rm_value, status, idempotency_key, expires_at, created_at, updated_at
  )
  values (
    v_code, v_email, v_cost, v_rm, 'active', nullif(v_idem, ''), v_exp, now(), now()
  );

  insert into public.nex4up_promo_codes (
    code, discount_type, discount_value, min_order_rm, max_per_customer,
    usage_limit, used_count, audience_type, allowed_users, is_first_purchase,
    is_active, expires_at, created_at, updated_at
  )
  values (
    v_code, 'fixed', v_rm, v_rm, 1,
    1, 0, 'specific_users', jsonb_build_array(v_email), false,
    true, v_exp, now(), now()
  )
  on conflict (code) do nothing;

  update public.nex4up_customer_state
  set points_balance = v_new_pts,
      wallet_payload = null,
      loyalty_payload = null,
      updated_at = now()
  where customer_email = v_email;

  update public.nex4up_profiles
  set points_balance_snapshot = v_new_pts,
      updated_at = now()
  where lower(email) = v_email;

  return jsonb_build_object(
    'ok', true,
    'success', true,
    'code', v_code,
    'discountValue', v_rm,
    'pointsCost', v_cost,
    'newPointsBalance', v_new_pts,
    'expiryDate', to_char(v_exp at time zone 'Asia/Kuala_Lumpur', 'YYYY-MM-DD'),
    'message', 'Redeemed! Your RM ' || trim(to_char(v_rm, '999990.00')) || ' voucher code is ' || v_code
  );
end;
$fn$;

-- -----------------------------------------------------------------------------
-- 3. Atomic Profile Frame Points Redemption & Equip RPC
-- -----------------------------------------------------------------------------
create or replace function public.nex4up_s7_redeem_profile_frame(
  p_email text,
  p_chat_token text,
  p_frame_id text
)
returns jsonb
language plpgsql
security definer
set search_path = public, private
as $fn$
declare
  v_email text := lower(trim(coalesce(p_email, '')));
  v_tok text := trim(coalesce(p_chat_token, ''));
  v_fid text := lower(left(trim(coalesce(p_frame_id, '')), 60));
  v_cost int := 0;
  v_fname text := '';
  v_rl jsonb;
  v_cs public.nex4up_customer_state%rowtype;
  v_pr public.nex4up_profiles%rowtype;
  v_owned boolean := false;
  v_cur_pts int := 0;
  v_new_pts int := 0;
  v_unlocked_arr text[];
  v_unlocked_json jsonb;
  v_cust jsonb;
begin
  if v_email = '' or v_tok = '' or not exists (
    select 1 from public.nex4up_chat_threads
    where email = v_email and chat_token = v_tok and is_registered = true
  ) then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_token', 'message', 'Please sign in again to redeem profile frames.');
  end if;

  if v_fid = 'frame_malaysia' then
    v_cost := 300; v_fname := 'Malaysia Pride Frame';
  elsif v_fid = 'frame_neon' then
    v_cost := 500; v_fname := 'Neon Cyber Pulse Frame';
  elsif v_fid = 'frame_crystal' then
    v_cost := 1200; v_fname := 'Crystal Frost Frame';
  elsif v_fid = 'frame_esports' then
    v_cost := 1500; v_fname := 'Esports Pro Circuit Frame';
  else
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_frame', 'message', 'Selected frame cannot be redeemed with points.');
  end if;

  v_rl := private._nex4up_s7_check_rate_limit('s7_redeem_frame:' || v_email, 'fail', 15, 300);
  if coalesce((v_rl->>'allowed')::boolean, true) = false then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'rate_limited', 'message', 'Too many frame requests. Please wait a moment.');
  end if;

  select * into v_cs from public.nex4up_customer_state where customer_email = v_email for update;
  select * into v_pr from public.nex4up_profiles where lower(email) = v_email limit 1;

  v_cur_pts := greatest(0, coalesce(v_cs.points_balance, v_pr.points_balance_snapshot, 0));
  v_owned := exists (
    select 1 from jsonb_array_elements_text(
      case when jsonb_typeof(v_cs.unlocked_frames) = 'array' then v_cs.unlocked_frames else '[]'::jsonb end
    ) x(val) where lower(trim(x.val)) = v_fid
  ) or (v_pr.unlocked_frames is not null and v_fid = any(v_pr.unlocked_frames));

  if v_owned then
    update public.nex4up_customer_state set equipped_frame = v_fid, updated_at = now() where customer_email = v_email;
    update public.nex4up_profiles set equipped_frame_id = v_fid, updated_at = now() where lower(email) = v_email;
    v_cust := private._nex4up_s7_build_customer_payload(v_email);
    return jsonb_build_object('ok', true, 'success', true, 'message', v_fname || ' already unlocked — equipped!', 'newPointsBalance', v_cur_pts, 'customer', v_cust);
  end if;

  if v_cur_pts < v_cost then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'insufficient_points', 'message', 'Need ' || v_cost || ' NEX Points (you have ' || v_cur_pts || ' Pts).');
  end if;

  v_new_pts := v_cur_pts - v_cost;

  select coalesce(array_agg(distinct f_id), array['frame_default', v_fid]::text[])
  into v_unlocked_arr
  from (
    select 'frame_default'::text as f_id
    union all
    select trim(x.val) from jsonb_array_elements_text(
      case when jsonb_typeof(v_cs.unlocked_frames) = 'array' then v_cs.unlocked_frames else '[]'::jsonb end
    ) as x(val) where trim(x.val) <> ''
    union all
    select trim(u.val) from unnest(coalesce(v_pr.unlocked_frames, array[]::text[])) as u(val) where trim(u.val) <> ''
    union all
    select v_fid
  ) merged;

  v_unlocked_json := to_jsonb(v_unlocked_arr);

  insert into public.nex4up_wallet_ledger (
    idempotency_key, customer_email, delta_points, balance_after, reason, reference_id, entry_source, created_at
  )
  values (
    'frame_redeem:' || v_email || ':' || v_fid || ':' || replace(gen_random_uuid()::text, '-', ''),
    v_email,
    -v_cost,
    v_new_pts,
    'Unlocked ' || v_fname || ' (-' || v_cost || ' Pts)',
    v_fid,
    'live_transaction',
    now()
  );

  insert into public.nex4up_customer_state (
    customer_email, points_balance, equipped_frame, unlocked_frames, updated_at
  )
  values (
    v_email, v_new_pts, v_fid, v_unlocked_json, now()
  )
  on conflict (customer_email) do update
  set points_balance = v_new_pts,
      equipped_frame = v_fid,
      unlocked_frames = v_unlocked_json,
      wallet_payload = null,
      loyalty_payload = null,
      updated_at = now();

  update public.nex4up_profiles
  set equipped_frame_id = v_fid,
      unlocked_frames = v_unlocked_arr,
      points_balance_snapshot = v_new_pts,
      updated_at = now()
  where lower(email) = v_email;

  v_cust := private._nex4up_s7_build_customer_payload(v_email);

  return jsonb_build_object(
    'ok', true,
    'success', true,
    'equippedFrameId', v_fid,
    'newPointsBalance', v_new_pts,
    'message', 'Unlocked & equipped ' || v_fname || '!',
    'customer', v_cust
  );
end;
$fn$;

-- -----------------------------------------------------------------------------
-- 4. Promo Code & Reward Voucher Validation RPC (Preserves Strict RM 5.00 Min Order)
-- -----------------------------------------------------------------------------
create or replace function public.nex4up_s7_validate_promo_code(
  p_code text,
  p_email text default '',
  p_subtotal_rm numeric default 0,
  p_session_token text default ''
)
returns jsonb
language plpgsql
security definer
set search_path = public, private
as $fn$
declare
  v_code text := upper(trim(coalesce(p_code, '')));
  v_email text := lower(trim(coalesce(p_email, '')));
  v_tok text := trim(coalesce(p_session_token, ''));
  v_sub numeric := greatest(0, coalesce(p_subtotal_rm, 0));
  v_promo public.nex4up_promo_codes%rowtype;
  v_rv public.nex4up_reward_vouchers%rowtype;
  v_found_in_promo boolean := false;
  v_min_ord numeric := 0;
  v_aud text := 'everyone';
  v_used_by_user int := 0;
  v_cs public.nex4up_customer_state%rowtype;
  v_pr public.nex4up_profiles%rowtype;
  v_cname text := '';
  v_rbx text := '';
  v_authed boolean := false;
  v_matched boolean := false;
  v_has_prior_order boolean := false;
  v_dtype text;
  v_dval numeric;
  v_desc text;
begin
  if v_code = '' then
    return jsonb_build_object('ok', true, 'valid', false, 'message', 'Please enter a promo code.');
  end if;

  select * into v_promo
  from public.nex4up_promo_codes
  where upper(code) = v_code
  limit 1;

  if v_promo.code is not null then
    v_found_in_promo := true;
  else
    select * into v_rv
    from public.nex4up_reward_vouchers
    where upper(voucher_code) = v_code
    limit 1;

    if v_rv.voucher_code is null then
      return jsonb_build_object('ok', true, 'valid', false, 'notFoundInSupabase', true, 'message', 'Invalid promo code.');
    end if;

    if v_rv.status <> 'active' then
      return jsonb_build_object('ok', true, 'valid', false, 'message', case when v_rv.status = 'used' then 'You have already used this coupon 1 time(s).' else 'Promo code has expired.' end);
    end if;

    if v_rv.expires_at is not null and v_rv.expires_at < now() then
      return jsonb_build_object('ok', true, 'valid', false, 'message', 'Promo code has expired.');
    end if;

    if v_email = '' or v_tok = '' or not exists (
      select 1 from public.nex4up_chat_threads
      where email = v_email and chat_token = v_tok and is_registered = true
    ) then
      return jsonb_build_object('ok', true, 'valid', false, 'requiresLogin', true, 'message', 'This coupon is reserved for specific accounts. Please sign in to your eligible NEX4UP account to apply it.');
    end if;

    if lower(v_rv.customer_email) <> v_email then
      return jsonb_build_object('ok', true, 'valid', false, 'message', 'This coupon code is not eligible for your account.');
    end if;

    if v_sub + 0.0001 < v_rv.rm_value then
      return jsonb_build_object('ok', true, 'valid', false, 'message', 'Minimum order amount is RM ' || trim(to_char(v_rv.rm_value, '999990.00')) || '.');
    end if;

    return jsonb_build_object(
      'ok', true,
      'valid', true,
      'code', upper(v_rv.voucher_code),
      'discountType', 'fixed',
      'discountValue', v_rv.rm_value,
      'minOrder', v_rv.rm_value,
      'maxPerCustomer', 1,
      'audienceType', 'specific_users',
      'isFirstPurchase', false,
      'description', 'NEX Points Reward (RM ' || trim(to_char(v_rv.rm_value, '999990.00')) || ' Off)'
    );
  end if;

  if not coalesce(v_promo.is_active, true) or v_promo.usage_limit = 0 then
    return jsonb_build_object('ok', true, 'valid', false, 'message', 'Promo code is currently disabled.');
  end if;

  if v_promo.expires_at is not null and v_promo.expires_at < now() then
    return jsonb_build_object('ok', true, 'valid', false, 'message', 'Promo code has expired.');
  end if;

  if v_promo.usage_limit > 0 and v_promo.used_count >= v_promo.usage_limit then
    return jsonb_build_object('ok', true, 'valid', false, 'message', 'Promo code usage limit reached.');
  end if;

  v_min_ord := greatest(0, coalesce(v_promo.min_order_rm, 0));
  if coalesce(v_promo.is_first_purchase, false) or v_code like 'WELCOME%' then
    v_min_ord := greatest(v_min_ord, 5.00);
  end if;

  if v_sub + 0.0001 < v_min_ord then
    return jsonb_build_object('ok', true, 'valid', false, 'message', 'Minimum order amount is RM ' || trim(to_char(v_min_ord, '999990.00')) || '.');
  end if;

  v_aud := lower(trim(coalesce(v_promo.audience_type, 'everyone')));
  if v_aud = 'specific_users' then
    if v_email <> '' and v_tok <> '' and exists (
      select 1 from public.nex4up_chat_threads
      where email = v_email and chat_token = v_tok and is_registered = true
    ) then
      v_authed := true;
    end if;

    if not v_authed then
      return jsonb_build_object(
        'ok', true,
        'valid', false,
        'requiresLogin', true,
        'message', 'This coupon is reserved for specific accounts. Please sign in to your eligible NEX4UP account to apply it.'
      );
    end if;

    select * into v_cs from public.nex4up_customer_state where customer_email = v_email limit 1;
    select * into v_pr from public.nex4up_profiles where lower(email) = v_email limit 1;
    v_cname := lower(trim(coalesce(nullif(v_cs.name, ''), v_pr.display_name, '')));
    v_rbx := lower(trim(coalesce(v_pr.roblox_username, v_cs.gamer_profile->>'robloxUsername', '')));

    select exists (
      select 1
      from jsonb_array_elements_text(
        case when jsonb_typeof(v_promo.allowed_users) = 'array' then v_promo.allowed_users else '[]'::jsonb end
      ) as au(val)
      where lower(trim(ltrim(au.val, '@'))) <> ''
        and lower(trim(ltrim(au.val, '@'))) in (v_email, v_cname, v_rbx)
    ) into v_matched;

    if not v_matched then
      return jsonb_build_object('ok', true, 'valid', false, 'message', 'This coupon code is not eligible for your account.');
    end if;
  end if;

  if coalesce(v_promo.max_per_customer, 0) > 0 and v_email <> '' then
    select count(*) into v_used_by_user
    from public.nex4up_coupon_redemptions
    where lower(customer_email) = v_email
      and upper(coupon_code) = v_code
      and coalesce(status, 'Applied') <> 'Voided';

    if v_used_by_user >= v_promo.max_per_customer then
      return jsonb_build_object('ok', true, 'valid', false, 'message', 'You have already used this coupon ' || v_promo.max_per_customer || ' time(s).');
    end if;
  end if;

  if coalesce(v_promo.is_first_purchase, false) and v_email <> '' then
    select exists (
      select 1 from public.nex4up_orders_live
      where lower(customer_email) = v_email
        and lower(trim(coalesce(payment_status, ''))) not in ('cancelled', 'refunded')
    ) into v_has_prior_order;

    if v_has_prior_order then
      return jsonb_build_object('ok', true, 'valid', false, 'message', 'This welcome coupon is valid for first-time purchases only.');
    end if;
  end if;

  v_dtype := case when lower(v_promo.discount_type) = 'percentage' then 'percentage' else 'fixed' end;
  v_dval := v_promo.discount_value;
  if coalesce(v_dval, 0) <= 0 then
    return jsonb_build_object('ok', true, 'valid', false, 'message', 'Invalid discount configuration.');
  end if;

  v_desc := 'Discount ' || case when v_dtype = 'percentage' then trim(to_char(v_dval, '999990.##')) || '%' else 'RM ' || trim(to_char(v_dval, '999990.00')) end ||
    case when v_min_ord > 0 then ' (min. order RM ' || trim(to_char(v_min_ord, '999990.00')) || ')' else '' end;

  return jsonb_build_object(
    'ok', true,
    'valid', true,
    'code', v_code,
    'discountType', v_dtype,
    'discountValue', v_dval,
    'minOrder', v_min_ord,
    'maxPerCustomer', coalesce(v_promo.max_per_customer, 1),
    'audienceType', case when v_aud = 'specific_users' then 'specific_users' else 'everyone' end,
    'isFirstPurchase', coalesce(v_promo.is_first_purchase, false),
    'description', v_desc
  );
end;
$fn$;

-- -----------------------------------------------------------------------------
-- 5. First-Purchase Pending Welcome Coupon Lookup RPC
-- -----------------------------------------------------------------------------
create or replace function public.nex4up_s7_get_pending_welcome_coupon(
  p_email text,
  p_chat_token text default ''
)
returns jsonb
language plpgsql
security definer
set search_path = public, private
as $fn$
declare
  v_email text := lower(trim(coalesce(p_email, '')));
  v_has_prior boolean := false;
  v_cs public.nex4up_customer_state%rowtype;
  v_promo public.nex4up_promo_codes%rowtype;
  v_min_ord numeric := 5.00;
begin
  if v_email = '' then
    return jsonb_build_object('ok', true, 'coupon', null, 'checkGas', false);
  end if;

  select exists (
    select 1 from public.nex4up_orders_live
    where lower(customer_email) = v_email
      and lower(trim(coalesce(payment_status, ''))) not in ('cancelled', 'refunded')
  ) or exists (
    select 1 from public.nex4up_admin_orders
    where lower(customer_email) = v_email
      and lower(trim(coalesce(payment_status, ''))) not in ('cancelled', 'refunded')
  ) into v_has_prior;

  if v_has_prior then
    return jsonb_build_object('ok', true, 'coupon', null, 'hasPriorOrders', true, 'checkGas', false);
  end if;

  select * into v_cs from public.nex4up_customer_state where customer_email = v_email limit 1;

  select * into v_promo
  from public.nex4up_promo_codes pc
  where pc.is_active = true
    and (pc.expires_at is null or pc.expires_at >= now())
    and (pc.usage_limit > 0 and pc.used_count < pc.usage_limit)
    and (pc.is_first_purchase = true or upper(pc.code) like 'WELCOME%')
    and (
      lower(coalesce(pc.audience_type, 'all')) in ('all', 'everyone', '')
      or exists (
        select 1 from jsonb_array_elements_text(
          case when jsonb_typeof(pc.allowed_users) = 'array' then pc.allowed_users else '[]'::jsonb end
        ) au(val)
        where lower(trim(ltrim(au.val, '@'))) = v_email
      )
    )
  order by pc.updated_at desc
  limit 1;

  if v_promo.code is not null then
    v_min_ord := greatest(5.00, coalesce(v_promo.min_order_rm, 5.00));
    return jsonb_build_object(
      'ok', true,
      'hasPriorOrders', false,
      'checkGas', false,
      'coupon', jsonb_build_object(
        'code', upper(v_promo.code),
        'discountType', case when lower(v_promo.discount_type) = 'percentage' then 'percentage' else 'fixed' end,
        'discountValue', v_promo.discount_value,
        'minOrder', v_min_ord,
        'isFirstPurchase', true,
        'description', '10% OFF Welcome Discount (min. order RM ' || trim(to_char(v_min_ord, '999990.00')) || ')'
      )
    );
  end if;

  if trim(coalesce(v_cs.referred_by_code, '')) <> '' then
    return jsonb_build_object(
      'ok', true,
      'hasPriorOrders', false,
      'checkGas', false,
      'coupon', jsonb_build_object(
        'code', 'WELCOME10',
        'discountType', 'percentage',
        'discountValue', 10,
        'minOrder', 5.00,
        'isFirstPurchase', true,
        'description', 'Welcome discount: 10% (min. order RM 5.00)'
      )
    );
  end if;

  return jsonb_build_object('ok', true, 'coupon', null, 'hasPriorOrders', false, 'checkGas', true);
end;
$fn$;

-- -----------------------------------------------------------------------------
-- 6. Mark Order Received RPC
-- -----------------------------------------------------------------------------
create or replace function public.nex4up_s7_mark_order_received(
  p_email text,
  p_chat_token text,
  p_order_id text
)
returns jsonb
language plpgsql
security definer
set search_path = public, private
as $fn$
declare
  v_email text := lower(trim(coalesce(p_email, '')));
  v_tok text := trim(coalesce(p_chat_token, ''));
  v_oid text := upper(trim(coalesce(p_order_id, '')));
  v_ord public.nex4up_orders_live%rowtype;
  v_patch jsonb;
begin
  if v_email = '' or v_tok = '' or not exists (
    select 1 from public.nex4up_chat_threads
    where email = v_email and chat_token = v_tok and is_registered = true
  ) then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_token', 'message', 'Please log in again to confirm delivery.');
  end if;

  if v_oid = '' then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'missing_order_id', 'message', 'Order ID is required.');
  end if;

  select * into v_ord
  from public.nex4up_orders_live
  where upper(order_id) = v_oid
    and lower(customer_email) = v_email
  for update;

  if v_ord.order_id is null then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'order_not_found', 'message', 'Order not found for your account.');
  end if;

  if lower(trim(coalesce(v_ord.payment_status, ''))) in ('cancelled', 'refunded') then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_status', 'message', 'Cancelled or refunded orders cannot be marked received.');
  end if;

  v_patch := jsonb_build_object(
    'Fulfilment Status', 'Delivered',
    '_customerStatus', 'Completed',
    '_tab', 'To Review'
  );

  update public.nex4up_orders_live
  set fulfilment_status = 'Delivered',
      customer_status = 'Completed',
      order_tab = 'To Review',
      order_payload = coalesce(order_payload, '{}'::jsonb) || v_patch,
      updated_at = now()
  where order_id = v_ord.order_id;

  update public.nex4up_admin_orders
  set fulfilment_status = 'Delivered',
      order_payload = coalesce(order_payload, '{}'::jsonb) || v_patch,
      updated_at = now()
  where upper(order_id) = v_oid;

  insert into public.nex4up_notification_outbox (
    event_type, channel, reference_id, idempotency_key, payload, status, created_at, updated_at
  )
  values (
    'order_received',
    'telegram',
    v_oid,
    'order_received:' || v_oid,
    jsonb_build_object('orderId', v_oid, 'customerEmail', v_email, 'status', 'Delivered'),
    'pending',
    now(),
    now()
  )
  on conflict (idempotency_key) do nothing;

  return jsonb_build_object(
    'ok', true,
    'success', true,
    'orderId', v_oid,
    'message', 'Order marked as received! Feel free to leave a verified review for +5 NEX Points.'
  );
end;
$fn$;

-- -----------------------------------------------------------------------------
-- 7. Cancel Unpaid Order RPC (with Idempotent Point Refund & Coupon Void)
-- -----------------------------------------------------------------------------
create or replace function public.nex4up_s7_cancel_unpaid_order(
  p_email text,
  p_chat_token text,
  p_order_id text
)
returns jsonb
language plpgsql
security definer
set search_path = public, private
as $fn$
declare
  v_email text := lower(trim(coalesce(p_email, '')));
  v_tok text := trim(coalesce(p_chat_token, ''));
  v_oid text := upper(trim(coalesce(p_order_id, '')));
  v_ord public.nex4up_orders_live%rowtype;
  v_adm public.nex4up_admin_orders%rowtype;
  v_refund_pts int := 0;
  v_cs public.nex4up_customer_state%rowtype;
  v_cur_pts int := 0;
  v_new_pts int := 0;
  v_patch jsonb;
begin
  if v_email = '' or v_tok = '' or not exists (
    select 1 from public.nex4up_chat_threads
    where email = v_email and chat_token = v_tok and is_registered = true
  ) then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_token', 'message', 'Please log in again to cancel your order.');
  end if;

  if v_oid = '' then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'missing_order_id', 'message', 'Order ID is required.');
  end if;

  select * into v_ord
  from public.nex4up_orders_live
  where upper(order_id) = v_oid
    and lower(customer_email) = v_email
  for update;

  if v_ord.order_id is null then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'order_not_found', 'message', 'Order not found for your account.');
  end if;

  if lower(trim(coalesce(v_ord.payment_status, ''))) = 'cancelled' then
    return jsonb_build_object('ok', true, 'success', true, 'orderId', v_oid, 'message', 'Order ' || v_oid || ' is already cancelled.');
  end if;

  if coalesce(v_ord.has_receipt, false) = true
     or lower(trim(coalesce(v_ord.payment_status, ''))) not in ('', 'awaiting payment', 'pending') then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'cannot_cancel', 'message', 'Orders with uploaded receipts or confirmed payments cannot be cancelled.');
  end if;

  v_patch := jsonb_build_object(
    'Payment Status', 'Cancelled',
    'Fulfilment Status', 'Cancelled',
    '_customerStatus', 'Cancelled',
    '_tab', 'Cancelled'
  );

  update public.nex4up_orders_live
  set payment_status = 'Cancelled',
      fulfilment_status = 'Cancelled',
      customer_status = 'Cancelled',
      order_tab = 'Cancelled',
      order_payload = coalesce(order_payload, '{}'::jsonb) || v_patch,
      updated_at = now()
  where order_id = v_ord.order_id;

  select * into v_adm
  from public.nex4up_admin_orders
  where upper(order_id) = v_oid
  for update;

  if v_adm.order_id is not null then
    update public.nex4up_admin_orders
    set payment_status = 'Cancelled',
        fulfilment_status = 'Cancelled',
        order_payload = coalesce(order_payload, '{}'::jsonb) || v_patch,
        updated_at = now()
    where order_id = v_adm.order_id;

    v_refund_pts := greatest(0, coalesce(v_adm.points_redeemed, 0));
  end if;

  if v_refund_pts > 0 and not exists (
    select 1 from public.nex4up_wallet_ledger
    where idempotency_key = 'cancel_refund:' || v_oid
  ) then
    select * into v_cs from public.nex4up_customer_state where customer_email = v_email for update;
    v_cur_pts := greatest(0, coalesce(v_cs.points_balance, 0));
    v_new_pts := v_cur_pts + v_refund_pts;

    insert into public.nex4up_wallet_ledger (
      idempotency_key, customer_email, delta_points, balance_after, reason, reference_id, entry_source, created_at
    )
    values (
      'cancel_refund:' || v_oid,
      v_email,
      v_refund_pts,
      v_new_pts,
      'Refunded Points from Cancelled Order ' || v_oid,
      v_oid,
      'live_transaction',
      now()
    )
    on conflict (idempotency_key) do nothing;

    update public.nex4up_customer_state
    set points_balance = v_new_pts,
        wallet_payload = null,
        loyalty_payload = null,
        updated_at = now()
    where customer_email = v_email;

    update public.nex4up_profiles
    set points_balance_snapshot = v_new_pts, updated_at = now()
    where lower(email) = v_email;
  end if;

  update public.nex4up_coupon_redemptions
  set status = 'Voided'
  where upper(order_id) = v_oid
    and coalesce(status, 'Applied') <> 'Voided';

  update public.nex4up_reward_vouchers
  set status = 'active',
      used_order_id = '',
      used_at = null,
      updated_at = now()
  where upper(used_order_id) = v_oid
    and status = 'used';

  return jsonb_build_object(
    'ok', true,
    'success', true,
    'orderId', v_oid,
    'pointsRefunded', v_refund_pts,
    'message', 'Order ' || v_oid || ' cancelled.' || case when v_refund_pts > 0 then ' ' || v_refund_pts || ' points refunded.' else '' end
  );
end;
$fn$;

-- -----------------------------------------------------------------------------
-- 8. Submit Product Review + Idempotent +5 NEX Points Reward RPC
-- -----------------------------------------------------------------------------
create or replace function public.nex4up_s7_submit_review_with_reward(
  p_email text,
  p_chat_token text,
  p_game_id text,
  p_order_id text default '',
  p_rating numeric default 5,
  p_comment text default ''
)
returns jsonb
language plpgsql
security definer
set search_path = public, private
as $fn$
declare
  v_email text := lower(trim(coalesce(p_email, '')));
  v_tok text := trim(coalesce(p_chat_token, ''));
  v_gid text := trim(coalesce(p_game_id, ''));
  v_oid text := upper(trim(coalesce(p_order_id, '')));
  v_rating numeric(3,1) := least(5.0, greatest(1.0, round(coalesce(p_rating, 5)::numeric, 1)));
  v_comment text := left(trim(coalesce(p_comment, '')), 1500);
  v_cs public.nex4up_customer_state%rowtype;
  v_pr public.nex4up_profiles%rowtype;
  v_cname text := 'Customer';
  v_avatar text := '';
  v_rkey text;
  v_ord public.nex4up_orders_live%rowtype;
  v_rev_id bigint;
  v_awarded int := 0;
  v_cur_pts int := 0;
  v_new_pts int := 0;
  v_reward_key text;
  v_existing_revs jsonb;
  v_avg numeric(3,2);
  v_cnt int;
begin
  if v_email = '' or v_tok = '' or not exists (
    select 1 from public.nex4up_chat_threads
    where email = v_email and chat_token = v_tok and is_registered = true
  ) then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_token', 'message', 'Please log in again to submit your review.');
  end if;

  if v_gid = '' then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'missing_game_id', 'message', 'Product ID is required.');
  end if;

  select * into v_cs from public.nex4up_customer_state where customer_email = v_email limit 1;
  select * into v_pr from public.nex4up_profiles where lower(email) = v_email limit 1;

  v_cname := coalesce(nullif(trim(v_cs.name), ''), nullif(trim(v_pr.display_name), ''), split_part(v_email, '@', 1), 'Customer');
  v_avatar := coalesce(
    nullif(trim(case when lower(coalesce(v_pr.avatar_mode, '')) = 'roblox' then v_pr.roblox_avatar_url else v_pr.custom_avatar_url end), ''),
    nullif(trim(v_pr.roblox_avatar_url), ''),
    nullif(trim(v_pr.custom_avatar_url), ''),
    ''
  );
  v_rkey := md5(v_email);

  if v_oid <> '' then
    select * into v_ord
    from public.nex4up_orders_live
    where upper(order_id) = v_oid
      and lower(customer_email) = v_email
    for update;

    if v_ord.order_id is null then
      return jsonb_build_object('ok', false, 'success', false, 'error', 'order_not_found', 'message', 'Order not found for your account.');
    end if;

    if lower(trim(coalesce(v_ord.payment_status, ''))) in ('cancelled', 'refunded') then
      return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_order_status', 'message', 'Cancelled orders cannot earn review points.');
    end if;
  end if;

  if v_oid <> '' then
    update public.nex4up_reviews_live
    set customer_name = v_cname,
        customer_profile_image = v_avatar,
        rating = v_rating,
        comment = v_comment,
        created_at = now()
    where upper(order_id) = v_oid
      and game_id = v_gid
    returning id into v_rev_id;
  end if;

  if v_rev_id is null then
    insert into public.nex4up_reviews_live (
      game_id, reviewer_key, customer_name, customer_profile_image, rating, comment, order_id, created_at
    )
    values (
      v_gid, v_rkey, v_cname, v_avatar, v_rating, v_comment, nullif(v_oid, ''), now()
    )
    on conflict (game_id, reviewer_key) do update
    set customer_name = excluded.customer_name,
        customer_profile_image = excluded.customer_profile_image,
        rating = excluded.rating,
        comment = excluded.comment,
        order_id = coalesce(excluded.order_id, public.nex4up_reviews_live.order_id),
        created_at = now()
    returning id into v_rev_id;
  end if;

  select coalesce(round(avg(rating)::numeric, 2), 0), count(*)::int
  into v_avg, v_cnt
  from public.nex4up_reviews_live
  where game_id = v_gid;

  update public.nex4up_products
  set avg_rating = v_avg,
      reviews_count = v_cnt,
      updated_at = now()
  where id::text = v_gid;

  if v_oid <> '' and v_ord.order_id is not null then
    select coalesce(
      jsonb_agg(distinct x.val),
      jsonb_build_array(v_gid)
    )
    into v_existing_revs
    from (
      select trim(e.val) as val
      from jsonb_array_elements_text(
        case when jsonb_typeof(v_ord.order_payload->'_reviewedProductIds') = 'array' then v_ord.order_payload->'_reviewedProductIds' else '[]'::jsonb end
      ) as e(val)
      where trim(e.val) <> ''
      union all
      select v_gid
    ) x;

    update public.nex4up_orders_live
    set order_payload = coalesce(order_payload, '{}'::jsonb) || jsonb_build_object('_reviewedProductIds', v_existing_revs),
        updated_at = now()
    where order_id = v_ord.order_id;

    update public.nex4up_admin_orders
    set order_payload = coalesce(order_payload, '{}'::jsonb) || jsonb_build_object('_reviewedProductIds', v_existing_revs),
        updated_at = now()
    where upper(order_id) = v_oid;

    v_reward_key := 'review_reward:' || v_oid || ':' || v_gid;
    if not exists (
      select 1 from public.nex4up_wallet_ledger where idempotency_key = v_reward_key
    ) then
      select * into v_cs from public.nex4up_customer_state where customer_email = v_email for update;
      v_cur_pts := greatest(0, coalesce(v_cs.points_balance, v_pr.points_balance_snapshot, 0));
      v_awarded := 5;
      v_new_pts := v_cur_pts + v_awarded;

      insert into public.nex4up_wallet_ledger (
        idempotency_key, customer_email, delta_points, balance_after, reason, reference_id, entry_source, created_at
      )
      values (
        v_reward_key,
        v_email,
        v_awarded,
        v_new_pts,
        'Verified Product Review Reward (+5 Pts)',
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
    else
      v_new_pts := greatest(0, coalesce(v_cs.points_balance, v_pr.points_balance_snapshot, 0));
    end if;
  else
    v_new_pts := greatest(0, coalesce(v_cs.points_balance, v_pr.points_balance_snapshot, 0));
  end if;

  return jsonb_build_object(
    'ok', true,
    'success', true,
    'pointsAwarded', v_awarded,
    'newPointsBalance', v_new_pts,
    'avgRating', v_avg,
    'reviewsCount', v_cnt,
    'message', case
      when v_awarded > 0 then 'Review submitted! +5 NEX Points added to your wallet.'
      else 'Review submitted!'
    end
  );
end;
$fn$;

-- -----------------------------------------------------------------------------
-- 9. Atomic Checkout Promo, Reward Voucher & Points Recording RPC
-- -----------------------------------------------------------------------------
create or replace function public.nex4up_s7_record_order_checkout_effects(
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
  v_promo_code text := upper(trim(coalesce(p_order->>'promo_code', '')));
  v_discount_rm numeric(10,2) := greatest(0, coalesce(nullif(trim(coalesce(p_order->>'discount_rm', '')), '')::numeric, 0));
  v_subtotal_rm numeric(10,2) := greatest(0, coalesce(nullif(trim(coalesce(p_order->>'subtotal_rm', '')), '')::numeric, 0));
  v_shipping_rm numeric(10,2) := greatest(0, coalesce(nullif(trim(coalesce(p_order->>'shipping_fee_rm', '')), '')::numeric, 0));
  v_pts_redeemed int := greatest(0, coalesce(nullif(trim(coalesce(p_order->>'points_redeemed', '')), '')::int, 0));
  v_robux_qty int := greatest(0, coalesce(nullif(trim(coalesce(p_order->>'robux_qty', '')), '')::int, 0));
  v_agent_code text := left(upper(trim(coalesce(p_order->>'agent_code', ''))), 40);
  v_items_jsonb jsonb := case when jsonb_typeof(p_order->'items_jsonb') = 'array' then p_order->'items_jsonb' else '[]'::jsonb end;
  v_reqs_jsonb jsonb := case when jsonb_typeof(p_order->'requirements_jsonb') in ('object', 'array') then p_order->'requirements_jsonb' else '{}'::jsonb end;
  v_cs public.nex4up_customer_state%rowtype;
  v_pr public.nex4up_profiles%rowtype;
  v_cur_pts int := 0;
  v_deduct int := 0;
  v_new_pts int := 0;
  v_promo_recorded boolean := false;
  v_points_recorded boolean := false;
begin
  if v_oid = '' or v_oid !~ '^ORD-[0-9]{8}-[A-Z0-9]{3,12}$' then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_order_id');
  end if;

  if v_email = '' or v_tok = '' or not exists (
    select 1 from public.nex4up_chat_threads
    where email = v_email and chat_token = v_tok and is_registered = true
  ) then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_token', 'message', 'Session verification required.');
  end if;

  update public.nex4up_admin_orders
  set subtotal_rm = v_subtotal_rm,
      discount_rm = v_discount_rm,
      points_redeemed = v_pts_redeemed,
      shipping_fee_rm = v_shipping_rm,
      promo_code = v_promo_code,
      agent_code = v_agent_code,
      robux_qty = v_robux_qty,
      items_jsonb = v_items_jsonb,
      requirements_jsonb = v_reqs_jsonb,
      updated_at = now()
  where upper(order_id) = v_oid
    and (lower(trim(customer_email)) = v_email or lower(trim(customer_email)) = '');

  if v_promo_code <> '' then
    if not exists (
      select 1 from public.nex4up_coupon_redemptions
      where upper(order_id) = v_oid
        and upper(coupon_code) = v_promo_code
        and coalesce(status, 'Applied') <> 'Voided'
    ) then
      insert into public.nex4up_coupon_redemptions (
        source_row_key, coupon_code, customer_email, order_id, discount_rm, status, used_at, created_at
      )
      values (
        'order:' || v_oid || ':' || v_promo_code,
        v_promo_code,
        v_email,
        v_oid,
        v_discount_rm,
        'Applied',
        now(),
        now()
      )
      on conflict (source_row_key) do nothing;

      update public.nex4up_promo_codes
      set used_count = used_count + 1,
          updated_at = now()
      where upper(code) = v_promo_code;

      update public.nex4up_reward_vouchers
      set status = 'used',
          used_order_id = v_oid,
          used_at = now(),
          updated_at = now()
      where upper(voucher_code) = v_promo_code
        and status = 'active';

      v_promo_recorded := true;
    end if;
  end if;

  if v_pts_redeemed > 0 and not exists (
    select 1 from public.nex4up_wallet_ledger
    where idempotency_key = 'order_redeem:' || v_oid
  ) then
    select * into v_cs
    from public.nex4up_customer_state
    where customer_email = v_email
    for update;

    select * into v_pr
    from public.nex4up_profiles
    where lower(email) = v_email
    limit 1;

    v_cur_pts := greatest(0, coalesce(v_cs.points_balance, v_pr.points_balance_snapshot, 0));
    v_deduct := least(v_cur_pts, v_pts_redeemed);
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

      v_points_recorded := true;
    end if;
  end if;

  return jsonb_build_object(
    'ok', true,
    'success', true,
    'orderId', v_oid,
    'promoRecorded', v_promo_recorded,
    'pointsRecorded', v_points_recorded,
    'pointsDeducted', v_deduct,
    'newPointsBalance', case when v_points_recorded then v_new_pts else v_cs.points_balance end
  );
end;
$fn$;

-- -----------------------------------------------------------------------------
-- 10. Explicit Grants & PostgREST Reload
-- -----------------------------------------------------------------------------
grant execute on function public.nex4up_s7_get_wallet_and_loyalty(text, text) to anon, authenticated, service_role;
grant execute on function public.nex4up_s7_redeem_points_for_voucher(text, text, int, text) to anon, authenticated, service_role;
grant execute on function public.nex4up_s7_redeem_profile_frame(text, text, text) to anon, authenticated, service_role;
grant execute on function public.nex4up_s7_validate_promo_code(text, text, numeric, text) to anon, authenticated, service_role;
grant execute on function public.nex4up_s7_get_pending_welcome_coupon(text, text) to anon, authenticated, service_role;
grant execute on function public.nex4up_s7_mark_order_received(text, text, text) to anon, authenticated, service_role;
grant execute on function public.nex4up_s7_cancel_unpaid_order(text, text, text) to anon, authenticated, service_role;
grant execute on function public.nex4up_s7_submit_review_with_reward(text, text, text, text, numeric, text) to anon, authenticated, service_role;
grant execute on function public.nex4up_s7_record_order_checkout_effects(jsonb, text) to anon, authenticated, service_role;

notify pgrst, 'reload schema';

select jsonb_build_object(
  'status', 'stage7_s3_transactional_rpcs_applied',
  's3_tx_rpcs_count', (
    select count(*) from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and p.proname in (
        'nex4up_s7_get_wallet_and_loyalty',
        'nex4up_s7_redeem_points_for_voucher',
        'nex4up_s7_redeem_profile_frame',
        'nex4up_s7_validate_promo_code',
        'nex4up_s7_get_pending_welcome_coupon',
        'nex4up_s7_mark_order_received',
        'nex4up_s7_cancel_unpaid_order',
        'nex4up_s7_submit_review_with_reward',
        'nex4up_s7_record_order_checkout_effects'
      )
  ),
  'wallet_ledger_rows', (select count(*) from public.nex4up_wallet_ledger),
  'promo_codes_rows', (select count(*) from public.nex4up_promo_codes),
  'promo_codes_zero_limit_count', (select count(*) from public.nex4up_promo_codes where usage_limit = 0),
  'reward_vouchers_rows', (select count(*) from public.nex4up_reward_vouchers)
) as verification_summary;
