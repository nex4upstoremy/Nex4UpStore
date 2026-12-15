-- =============================================================================
-- NEX4UP Stage 2 Phase 3 — Registration Availability, OTP Auth Sync & Session Read
-- Target Project: sgmyphflffpeqjmivfwq (Production)
-- Date: 2026-12-15
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 1. Private Helper: Non-Destructive Customer / Profile / Chat Thread Upsert
-- -----------------------------------------------------------------------------
create or replace function private._nex4up_s7_upsert_customer_record(
  p_email text,
  p_customer jsonb default '{}'::jsonb
)
returns void
language plpgsql
security definer
set search_path = public, private
as $fn$
declare
  v_email text := lower(trim(coalesce(p_email, '')));
  v_c jsonb := coalesce(p_customer, '{}'::jsonb);
  v_name text := left(trim(coalesce(nullif(v_c->>'name', ''), nullif(v_c->>'displayName', ''), '')), 120);
  v_phone text := left(trim(coalesce(v_c->>'phone', '')), 40);
  v_ref_code text := nullif(upper(trim(coalesce(v_c->>'referralCode', v_c->>'referral_code', ''))), '');
  v_ref_by text := upper(trim(coalesce(v_c->>'referredBy', v_c->>'referred_by_code', '')));
  v_avatar text := left(trim(coalesce(v_c->>'profileImage', v_c->>'custom_avatar_url', '')), 500);
  v_has_pts boolean := (v_c ? 'points') and trim(coalesce(v_c->>'points', '')) ~ '^-?[0-9]+$';
  v_pts int := case when v_has_pts then (v_c->>'points')::int else 0 end;
  v_eq_frame text := coalesce(nullif(trim(coalesce(v_c->>'equippedFrameId', v_c->>'equipped_frame', '')), ''), 'frame_default');
  v_privacy_mode text := case
    when lower(trim(coalesce(v_c->>'privacyMode', ''))) in ('private', 'leaderboard_only') then lower(trim(v_c->>'privacyMode'))
    else 'public'
  end;
  v_show_socials boolean := coalesce((v_c->>'showSocialHandles')::boolean, true);
  v_pub_prof boolean := case
    when v_c ? 'publicProfile' then coalesce((v_c->>'publicProfile')::boolean, true)
    else (v_privacy_mode = 'public')
  end;
  v_priv_obj jsonb := jsonb_build_object('privacyMode', v_privacy_mode, 'showSocialHandles', v_show_socials);
  v_rbx_user text := left(trim(coalesce(v_c->>'robloxUsername', '')), 80);
  v_rbx_id text := left(trim(coalesce(v_c->>'robloxUserId', '')), 60);
  v_rbx_avatar text := left(trim(coalesce(v_c->>'robloxAvatarUrl', '')), 500);
  v_unlocked_json jsonb := case
    when jsonb_typeof(v_c->'unlockedFrames') = 'array' and jsonb_array_length(v_c->'unlockedFrames') > 0
    then v_c->'unlockedFrames'
    else '["frame_default"]'::jsonb
  end;
  v_unlocked_arr text[];
begin
  if v_email = '' or v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
    return;
  end if;

  select coalesce(array_agg(x.val), array['frame_default']::text[])
  into v_unlocked_arr
  from jsonb_array_elements_text(v_unlocked_json) as x(val)
  where trim(x.val) <> '';

  insert into public.nex4up_customer_state (
    customer_email, points_balance, wishlist_ids, name, phone,
    referral_code, referred_by_code, equipped_frame, unlocked_frames,
    privacy_settings, gamer_profile, gaming_accounts, updated_at
  )
  values (
    v_email,
    greatest(0, v_pts),
    '[]'::jsonb,
    v_name,
    v_phone,
    v_ref_code,
    v_ref_by,
    v_eq_frame,
    v_unlocked_json,
    v_priv_obj,
    jsonb_strip_nulls(jsonb_build_object(
      'displayName', nullif(v_name, ''),
      'robloxUsername', nullif(v_rbx_user, ''),
      'robloxUserId', nullif(v_rbx_id, ''),
      'robloxAvatarUrl', nullif(v_rbx_avatar, '')
    )),
    coalesce(v_c->'gamingAccounts', '{}'::jsonb),
    now()
  )
  on conflict (customer_email) do update
  set name = case when excluded.name <> '' then excluded.name else public.nex4up_customer_state.name end,
      phone = case when excluded.phone <> '' then excluded.phone else public.nex4up_customer_state.phone end,
      referral_code = coalesce(excluded.referral_code, public.nex4up_customer_state.referral_code),
      referred_by_code = case when excluded.referred_by_code <> '' then excluded.referred_by_code else public.nex4up_customer_state.referred_by_code end,
      points_balance = case when v_has_pts then greatest(0, v_pts) else public.nex4up_customer_state.points_balance end,
      equipped_frame = case when excluded.equipped_frame <> 'frame_default' then excluded.equipped_frame else coalesce(nullif(public.nex4up_customer_state.equipped_frame, ''), 'frame_default') end,
      unlocked_frames = case
        when jsonb_array_length(coalesce(public.nex4up_customer_state.unlocked_frames, '[]'::jsonb)) > 0
        then public.nex4up_customer_state.unlocked_frames
        else excluded.unlocked_frames
      end,
      gamer_profile = coalesce(public.nex4up_customer_state.gamer_profile, '{}'::jsonb) || excluded.gamer_profile,
      updated_at = now();

  insert into public.nex4up_profiles (
    email, display_name, roblox_username, roblox_user_id, roblox_avatar_url,
    custom_avatar_url, avatar_mode, equipped_frame_id, unlocked_frames,
    public_profile, points_balance_snapshot, updated_at, created_at
  )
  values (
    v_email,
    coalesce(nullif(v_name, ''), split_part(v_email, '@', 1)),
    v_rbx_user,
    v_rbx_id,
    v_rbx_avatar,
    v_avatar,
    case when lower(trim(coalesce(v_c->>'avatarMode', ''))) = 'roblox' then 'roblox' else 'custom' end,
    v_eq_frame,
    v_unlocked_arr,
    v_pub_prof,
    greatest(0, v_pts),
    now(),
    now()
  )
  on conflict (email) do update
  set display_name = case when nullif(v_name, '') is not null then v_name else public.nex4up_profiles.display_name end,
      roblox_username = case when v_rbx_user <> '' then v_rbx_user else public.nex4up_profiles.roblox_username end,
      roblox_user_id = case when v_rbx_id <> '' then v_rbx_id else public.nex4up_profiles.roblox_user_id end,
      roblox_avatar_url = case when v_rbx_avatar <> '' then v_rbx_avatar else public.nex4up_profiles.roblox_avatar_url end,
      custom_avatar_url = case when v_avatar <> '' then v_avatar else public.nex4up_profiles.custom_avatar_url end,
      points_balance_snapshot = case when v_has_pts then greatest(0, v_pts) else public.nex4up_profiles.points_balance_snapshot end,
      updated_at = now();

  insert into public.nex4up_chat_threads (email, customer_name, is_registered)
  values (v_email, left(coalesce(nullif(v_name, ''), split_part(v_email, '@', 1)), 120), true)
  on conflict (email) do update
  set is_registered = true,
      customer_name = case
        when excluded.customer_name <> '' and trim(coalesce(public.nex4up_chat_threads.customer_name, '')) = ''
        then excluded.customer_name
        else public.nex4up_chat_threads.customer_name
      end,
      updated_at = now();
end;
$fn$;

-- -----------------------------------------------------------------------------
-- 2. Fast Pre-Registration Availability & Referral Check (< 100 ms)
-- -----------------------------------------------------------------------------
create or replace function public.nex4up_s7_check_registration_availability(
  p_email text,
  p_name text default '',
  p_referral_code text default ''
)
returns jsonb
language plpgsql
security definer
set search_path = public, private
as $fn$
declare
  v_email text := lower(trim(coalesce(p_email, '')));
  v_name text := trim(coalesce(p_name, ''));
  v_ref text := upper(trim(coalesce(p_referral_code, '')));
  v_rl jsonb;
  v_email_taken boolean := false;
  v_name_taken boolean := false;
  v_ref_valid boolean := true;
begin
  if v_email = '' or v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
    return jsonb_build_object(
      'ok', false,
      'available', false,
      'emailTaken', false,
      'nameTaken', false,
      'referralValid', true,
      'error', 'invalid_email',
      'message', 'Please enter a valid email address.'
    );
  end if;

  v_rl := private._nex4up_s7_check_rate_limit('regchk:' || v_email, 'check', 25, 600);
  if coalesce((v_rl->>'allowed')::boolean, true) = false then
    return jsonb_build_object(
      'ok', false,
      'available', false,
      'error', 'rate_limited',
      'message', 'Too many verification checks. Please wait a few minutes.'
    );
  end if;
  perform private._nex4up_s7_check_rate_limit('regchk:' || v_email, 'fail', 25, 600);

  v_email_taken := exists (select 1 from public.nex4up_customer_state where customer_email = v_email)
                   or exists (select 1 from public.nex4up_profiles where lower(trim(email)) = v_email)
                   or exists (select 1 from private.nex4up_legacy_auth_digests where email = v_email);

  if v_name <> '' then
    v_name_taken := exists (
      select 1 from public.nex4up_customer_state
      where lower(trim(name)) = lower(v_name) and customer_email <> v_email
    ) or exists (
      select 1 from public.nex4up_profiles
      where lower(trim(display_name)) = lower(v_name) and lower(trim(email)) <> v_email
    );
  end if;

  if v_ref <> '' then
    v_ref_valid := exists (
      select 1 from public.nex4up_customer_state
      where upper(trim(coalesce(referral_code, ''))) = v_ref and customer_email <> v_email
    );
  end if;

  return jsonb_build_object(
    'ok', true,
    'available', (not v_email_taken and not v_name_taken),
    'emailTaken', v_email_taken,
    'nameTaken', v_name_taken,
    'referralValid', v_ref_valid,
    'message', case
      when v_email_taken then 'An account with this email already exists.'
      when v_name_taken then 'Username "' || v_name || '" is already taken. Please choose another.'
      when not v_ref_valid then 'Referral code "' || v_ref || '" was not found.'
      else 'Available'
    end
  );
end;
$fn$;

-- -----------------------------------------------------------------------------
-- 3. Fast Token-Verified Session Hydration for restoreCustomerSession()
-- -----------------------------------------------------------------------------
create or replace function public.nex4up_s7_get_customer_session(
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
  v_cust jsonb;
  v_cs public.nex4up_customer_state%rowtype;
begin
  if v_email = '' or v_tok = '' or not exists (
    select 1 from public.nex4up_chat_threads
    where email = v_email and chat_token = v_tok and is_registered = true
  ) then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_token', 'message', 'Session verification required.');
  end if;

  v_cust := private._nex4up_s7_build_customer_payload(v_email);
  select * into v_cs from public.nex4up_customer_state where customer_email = v_email limit 1;

  return jsonb_build_object(
    'ok', true,
    'success', true,
    'chatToken', coalesce(v_cust->>'chatToken', v_tok),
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

-- -----------------------------------------------------------------------------
-- 4. Service-Role Dual-Write Auth & Bcrypt Digest Sync (Called by GAS OTP Auth)
-- -----------------------------------------------------------------------------
create or replace function public.nex4up_s7_service_sync_customer_auth(
  p_email text,
  p_raw_password text default null,
  p_customer jsonb default '{}'::jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public, private
as $fn$
declare
  v_email text := lower(trim(coalesce(p_email, '')));
  v_pwd text := coalesce(p_raw_password, '');
  v_cust jsonb;
begin
  if v_email = '' or v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_email');
  end if;

  perform private._nex4up_s7_upsert_customer_record(v_email, p_customer);

  if p_raw_password is not null and length(trim(v_pwd)) >= 6 and length(v_pwd) <= 128 then
    insert into private.nex4up_legacy_auth_digests (email, digest_hex, digest_algo, created_at)
    values (v_email, extensions.crypt(v_pwd, extensions.gen_salt('bf', 10)), 'bcrypt', now())
    on conflict (email) do update
    set digest_hex = excluded.digest_hex,
        digest_algo = 'bcrypt';

    perform private._nex4up_s7_check_rate_limit('login:' || v_email, 'reset', 8, 900);
    perform private._nex4up_s7_check_rate_limit('pwdchg:' || v_email, 'reset', 6, 900);
  end if;

  v_cust := private._nex4up_s7_build_customer_payload(v_email);

  return jsonb_build_object(
    'ok', true,
    'success', true,
    'chatToken', coalesce(v_cust->>'chatToken', ''),
    'customer', v_cust
  );
end;
$fn$;

-- -----------------------------------------------------------------------------
-- 5. Safe Client Sync After Verified Registration / Token-Gated Session
--    (Blocks overwriting existing users unless valid chat_token is presented)
-- -----------------------------------------------------------------------------
create or replace function public.nex4up_s7_sync_verified_auth_client(
  p_email text,
  p_raw_password text default null,
  p_customer jsonb default '{}'::jsonb,
  p_chat_token text default ''
)
returns jsonb
language plpgsql
security definer
set search_path = public, private
as $fn$
declare
  v_email text := lower(trim(coalesce(p_email, '')));
  v_tok text := trim(coalesce(p_chat_token, ''));
  v_pwd text := coalesce(p_raw_password, '');
  v_has_digest boolean := false;
  v_has_state boolean := false;
  v_valid_tok boolean := false;
  v_cust jsonb;
  v_cs public.nex4up_customer_state%rowtype;
begin
  if v_email = '' or v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'invalid_email');
  end if;

  v_has_digest := exists (select 1 from private.nex4up_legacy_auth_digests where email = v_email);
  v_has_state := exists (select 1 from public.nex4up_customer_state where customer_email = v_email);
  v_valid_tok := (v_tok <> '' and exists (
    select 1 from public.nex4up_chat_threads
    where email = v_email and chat_token = v_tok and is_registered = true
  ));

  -- Existing accounts must present a valid registered chatToken; brand-new signups without digest & state may seed once
  if (v_has_digest or v_has_state) and not v_valid_tok then
    return jsonb_build_object('ok', false, 'success', false, 'error', 'auth_required', 'message', 'Session verification required.');
  end if;

  perform private._nex4up_s7_upsert_customer_record(v_email, p_customer);

  if p_raw_password is not null and length(trim(v_pwd)) >= 6 and length(v_pwd) <= 128 then
    if not v_has_digest or v_valid_tok then
      insert into private.nex4up_legacy_auth_digests (email, digest_hex, digest_algo, created_at)
      values (v_email, extensions.crypt(v_pwd, extensions.gen_salt('bf', 10)), 'bcrypt', now())
      on conflict (email) do update
      set digest_hex = excluded.digest_hex,
          digest_algo = 'bcrypt';
    end if;
  end if;

  v_cust := private._nex4up_s7_build_customer_payload(v_email);
  select * into v_cs from public.nex4up_customer_state where customer_email = v_email limit 1;

  return jsonb_build_object(
    'ok', true,
    'success', true,
    'chatToken', coalesce(v_cust->>'chatToken', ''),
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

-- -----------------------------------------------------------------------------
-- 6. Privilege Matrix & Schema Cache Reload
-- -----------------------------------------------------------------------------
revoke all on function private._nex4up_s7_upsert_customer_record(text, jsonb) from public, anon, authenticated;
grant execute on function private._nex4up_s7_upsert_customer_record(text, jsonb) to service_role;

revoke all on function public.nex4up_s7_service_sync_customer_auth(text, text, jsonb) from public, anon, authenticated;
grant execute on function public.nex4up_s7_service_sync_customer_auth(text, text, jsonb) to service_role;

grant execute on function public.nex4up_s7_check_registration_availability(text, text, text) to anon, authenticated, service_role;
grant execute on function public.nex4up_s7_get_customer_session(text, text) to anon, authenticated, service_role;
grant execute on function public.nex4up_s7_sync_verified_auth_client(text, text, jsonb, text) to anon, authenticated, service_role;

notify pgrst, 'reload schema';

select jsonb_build_object(
  'status', 'stage7_s2_phase3_applied',
  's7_public_rpcs', (
    select count(*) from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname like 'nex4up_s7_%'
  ),
  'bcrypt_digests', (select count(*) from private.nex4up_legacy_auth_digests where digest_algo = 'bcrypt'),
  'total_digests', (select count(*) from private.nex4up_legacy_auth_digests)
) as verification_summary;
