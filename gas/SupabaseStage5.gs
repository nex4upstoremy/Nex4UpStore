// ============================================================================
// NEX4UPSTORE — SUPABASE STAGE 5: FULL HYBRID PARITY
// Mirrors Customer State (Points, Wishlist, Loyalty, Wallet, Referrals,
// Partner), Reviews, Payment QRs, and Remaining Admin Tab Caches to Supabase
// while keeping Google Sheets/Drive as authoritative backup & media store.
// ============================================================================

var _sbS5PushingCacheKeys = {};
var _sbS5BootstrappingEmails = {};

function _sbS5PushAdminCache(cacheKey, payload, shouldBroadcast) {
  const key = String(cacheKey || '').trim();
  if (!key || !payload || typeof payload !== 'object') {
    return { ok: false, reason: 'Invalid cache key or payload' };
  }
  if (_sbS5PushingCacheKeys[key]) return { ok: false, skipped: 'reentrant' };
  _sbS5PushingCacheKeys[key] = true;
  try {
    const res = _sbChatCallRpc('nex4up_s4_service_set_admin_cache', {
      p_cache_key: key,
      p_payload: payload
    });
    if (res.ok && res.data && res.data.ok) {
      if (shouldBroadcast === true && typeof _sbS4BroadcastAdminEvent === 'function') {
        _sbS4BroadcastAdminEvent('admin_cache_updated', {
          cacheKey: key,
          updatedAt: new Date().toISOString()
        });
      }
      return { ok: true, cacheKey: key };
    }
    Logger.log('⚠️ _sbS5PushAdminCache(' + key + ') HTTP ' + res.status + ': ' + String(res.raw || res.error || '').slice(0, 180));
    return { ok: false, status: res.status };
  } catch (e) {
    Logger.log('⚠️ _sbS5PushAdminCache error: ' + e.message);
    return { ok: false, error: e.message };
  } finally {
    delete _sbS5PushingCacheKeys[key];
  }
}

function _sbS5InvalidateAdminCache(cacheKey) {
  const key = String(cacheKey || '').trim();
  if (!key) return { ok: false, reason: 'Invalid cache key' };
  try {
    const res = _sbChatCallRpc('nex4up_s5_service_invalidate_admin_cache', {
      p_cache_key: key
    });
    if (res.ok && res.data && res.data.ok) {
      if (typeof _sbS4BroadcastAdminEvent === 'function') {
        _sbS4BroadcastAdminEvent('admin_cache_updated', {
          cacheKey: key,
          invalidated: true,
          updatedAt: new Date().toISOString()
        });
      }
      return { ok: true, cacheKey: key, deleted: res.data.deleted || 0 };
    }
    Logger.log('⚠️ _sbS5InvalidateAdminCache(' + key + ') HTTP ' + res.status + ': ' + String(res.raw || res.error || '').slice(0, 180));
    return { ok: false, status: res.status };
  } catch (e) {
    Logger.log('⚠️ _sbS5InvalidateAdminCache error: ' + e.message);
    return { ok: false, error: e.message };
  }
}

function _sbS5PushPaymentQrsCache(qrsObj) {
  try {
    if (!qrsObj || typeof qrsObj !== 'object') {
      return { ok: false, reason: 'Invalid payment QRs object' };
    }
    const res = _sbChatCallRpc('nex4up_s2_service_set_store_cache', {
      p_cache_key: 'payment_qrs_v1',
      p_payload: qrsObj
    });
    if (res.ok && res.data && res.data.ok) {
      return { ok: true };
    }
    Logger.log('⚠️ _sbS5PushPaymentQrsCache HTTP ' + res.status + ': ' + String(res.raw || res.error || '').slice(0, 180));
    return { ok: false, status: res.status };
  } catch (e) {
    Logger.log('⚠️ _sbS5PushPaymentQrsCache error: ' + e.message);
    return { ok: false, error: e.message };
  }
}

function _sbS5SyncGameReviews(gameId, reviewsArr) {
  try {
    const gid = String(gameId || '').trim();
    if (!gid) return { ok: false, reason: 'Missing gameId' };
    const cleanReviews = Array.isArray(reviewsArr) ? reviewsArr : [];
    const res = _sbChatCallRpc('nex4up_s5_service_replace_game_reviews', {
      p_game_id: gid,
      p_reviews: cleanReviews
    });
    if (res.ok && res.data && res.data.ok) {
      return { ok: true, gameId: gid, count: res.data.count || 0 };
    }
    Logger.log('⚠️ _sbS5SyncGameReviews(' + gid + ') HTTP ' + res.status + ': ' + String(res.raw || res.error || '').slice(0, 180));
    return { ok: false, status: res.status };
  } catch (e) {
    Logger.log('⚠️ _sbS5SyncGameReviews error: ' + e.message);
    return { ok: false, error: e.message };
  }
}

function _sbS5UpsertSingleReview(gameId, email, customerName, profileImg, rating, comment) {
  try {
    const gid = String(gameId || '').trim();
    const em = String(email || '').trim().toLowerCase();
    if (!gid || !em) return { ok: false, reason: 'Missing gameId or email' };
    const res = _sbChatCallRpc('nex4up_s5_service_upsert_single_review', {
      p_game_id: gid,
      p_email: em,
      p_customer_name: String(customerName || '').trim() || 'Anonymous',
      p_profile_image: String(profileImg || '').trim(),
      p_rating: Number(rating) || 5,
      p_comment: String(comment || ''),
      p_created_at: new Date().toISOString()
    });
    if (res.ok && res.data && res.data.ok) {
      return { ok: true, gameId: gid };
    }
    Logger.log('⚠️ _sbS5UpsertSingleReview(' + gid + ') HTTP ' + res.status + ': ' + String(res.raw || res.error || '').slice(0, 180));
    return { ok: false, status: res.status };
  } catch (e) {
    Logger.log('⚠️ _sbS5UpsertSingleReview error: ' + e.message);
    return { ok: false, error: e.message };
  }
}

function _sbS5UpsertCustomerState(email, patchObj, shouldBroadcast) {
  try {
    const cleanEmail = String(email || '').trim().toLowerCase();
    if (!cleanEmail || !patchObj || typeof patchObj !== 'object') {
      return { ok: false, reason: 'Invalid email or patch' };
    }
    if (_sbS5BootstrappingEmails[cleanEmail]) {
      return { ok: true, deferredToBootstrap: true };
    }
    const res = _sbChatCallRpc('nex4up_s5_service_upsert_customer_state', {
      p_email: cleanEmail,
      p_patch: patchObj
    });
    if (res.ok && res.data && res.data.ok) {
      if (shouldBroadcast === true && typeof _sbS2BroadcastEvent === 'function') {
        try {
          const thr = _sbChatCallRpc('nex4up_chat_service_ensure_thread', {
            p_email: cleanEmail,
            p_name: '',
            p_is_registered: true
          });
          if (thr.ok && thr.data && thr.data.chat_token) {
            _sbS2BroadcastEvent(thr.data.chat_token, 'customer_state_updated', {
              email: cleanEmail,
              updatedKeys: Object.keys(patchObj)
            });
          }
        } catch (_) {}
      }
      return { ok: true, email: cleanEmail };
    }
    Logger.log('⚠️ _sbS5UpsertCustomerState HTTP ' + res.status + ': ' + String(res.raw || res.error || '').slice(0, 180));
    return { ok: false, status: res.status };
  } catch (e) {
    Logger.log('⚠️ _sbS5UpsertCustomerState error: ' + e.message);
    return { ok: false, error: e.message };
  }
}

function getCustomerStage5Bootstrap(email, sessionToken) {
  const cleanEmail = String(email || '').trim().toLowerCase();
  if (!cleanEmail || !sessionToken || typeof _verifyCustomerSession !== 'function' || !_verifyCustomerSession(cleanEmail, sessionToken)) {
    return { success: false, message: 'Unauthorized: please sign in again.' };
  }
  if (_sbS5BootstrappingEmails[cleanEmail]) {
    return { success: false, message: 'Bootstrap already in progress.' };
  }

  _sbS5BootstrappingEmails[cleanEmail] = true;
  try {
    const stateObj = {};

    try {
      if (typeof getCustomerPoints === 'function') {
        stateObj.pointsBalance = parseInt(getCustomerPoints(cleanEmail), 10) || 0;
      }
    } catch (_) {}

    try {
      if (typeof getWishlistIds === 'function') {
        const wIds = getWishlistIds(cleanEmail);
        if (Array.isArray(wIds)) stateObj.wishlistIds = wIds;
      }
    } catch (_) {}

    try {
      if (typeof getCustomerLoyaltyStatus === 'function') {
        const loy = getCustomerLoyaltyStatus(cleanEmail, sessionToken);
        if (loy && loy.success) {
          stateObj.loyalty = loy;
          if (loy.pointsBalance !== undefined) {
            stateObj.pointsBalance = parseInt(loy.pointsBalance, 10) || 0;
          }
        }
      }
    } catch (_) {}

    try {
      if (typeof getCustomerWalletAndVouchers === 'function') {
        const wal = getCustomerWalletAndVouchers(cleanEmail, sessionToken);
        if (wal && wal.success) {
          stateObj.wallet = wal;
          if (wal.pointsBalance !== undefined) {
            stateObj.pointsBalance = parseInt(wal.pointsBalance, 10) || 0;
          }
        }
      }
    } catch (_) {}

    try {
      if (typeof getCustomerReferralData === 'function') {
        const ref = getCustomerReferralData(cleanEmail);
        if (ref && typeof ref === 'object') stateObj.referral = ref;
      }
    } catch (_) {}

    try {
      if (typeof getSalesTeam === 'function' && typeof getSalespersonDashboard === 'function') {
        const team = getSalesTeam();
        const isPartner = Array.isArray(team) && team.some(function (a) {
          return String((a && a.email) || '').trim().toLowerCase() === cleanEmail;
        });
        if (isPartner) {
          const pd = getSalespersonDashboard(cleanEmail);
          if (pd && pd.success) stateObj.partner = pd;
        }
      }
    } catch (_) {}

    delete _sbS5BootstrappingEmails[cleanEmail];
    _sbS5UpsertCustomerState(cleanEmail, stateObj, false);

    let chatToken = '';
    try {
      const thr = _sbChatCallRpc('nex4up_chat_service_ensure_thread', {
        p_email: cleanEmail,
        p_name: '',
        p_is_registered: true
      });
      if (thr.ok && thr.data && thr.data.chat_token) {
        chatToken = String(thr.data.chat_token);
      }
    } catch (_) {}

    return {
      success: true,
      state: stateObj,
      chatToken: chatToken
    };
  } catch (e) {
    Logger.log('⚠️ getCustomerStage5Bootstrap error: ' + e.message);
    return { success: false, message: 'Could not sync Stage 5 customer state.' };
  } finally {
    delete _sbS5BootstrappingEmails[cleanEmail];
  }
}

function _sbS7SyncCustomerAuth(email, rawPasswordOpt, customerObjOpt) {
  try {
    const cleanEmail = String(email || '').trim().toLowerCase();
    if (!cleanEmail) return { ok: false, reason: 'Missing email' };
    const rpcPayload = {
      p_email: cleanEmail,
      p_raw_password: (rawPasswordOpt && String(rawPasswordOpt).trim().length >= 6) ? String(rawPasswordOpt) : null,
      p_customer: (customerObjOpt && typeof customerObjOpt === 'object') ? customerObjOpt : {}
    };
    const res = _sbChatCallRpc('nex4up_s7_service_sync_customer_auth', rpcPayload);
    if (res && res.ok && res.data && res.data.ok) {
      return res.data;
    }
    Logger.log('⚠️ _sbS7SyncCustomerAuth HTTP ' + (res && res.status) + ': ' + String((res && (res.raw || res.error)) || '').slice(0, 180));
    return { ok: false, status: res && res.status };
  } catch (e) {
    Logger.log('⚠️ _sbS7SyncCustomerAuth error: ' + e.message);
    return { ok: false, error: e.message };
  }
}
