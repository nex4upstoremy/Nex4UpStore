// ============================================================================
// NEX4UPSTORE — SUPABASE STAGE 2: INSTANT STOREFRONT, LIVE ORDERS & LIVE BELL
// Safe additive GAS module loaded alongside Code.gs & SupabaseChatStage1.gs.
// Mirrors public Storefront Bootstrap, Order Lifecycle & Notifications ->
// Supabase + Realtime Broadcast, while keeping Admin UI untouched & zero PII leaks.
// ============================================================================

const _SB_S2_STORE_CACHE_KEY = 'store_bootstrap_v1';
const _SB_S2_WARM_MARKER_KEY = 'sb_s2_store_warmed_v1';
const _SB_S2_ADMIN_ONLY_KEYS = {
  'cost': true,
  'cost (rm)': true,
  'cost price': true,
  'profit': true,
  'profit (rm)': true,
  'margin': true,
  'supplier': true,
  'admin notes': true,
  'internal notes': true
};

var _sbS2RefreshingStore = false;

function _sbS2BroadcastEvent(chatToken, eventName, payloadObj) {
  try {
    const tok = String(chatToken || '').trim();
    const evt = String(eventName || '').trim();
    if (!tok || !evt || !payloadObj) return { ok: false, reason: 'Missing broadcast params' };
    const secKey = _sbChatGetSecretKey();
    if (!secKey) return { ok: false, reason: 'Missing SUPABASE_SECRET_KEY' };

    const url = _sbChatGetBaseUrl() + '/realtime/v1/api/broadcast';
    const res = UrlFetchApp.fetch(url, {
      method: 'post',
      contentType: 'application/json',
      headers: _sbChatBuildHeaders(secKey),
      payload: JSON.stringify({
        messages: [
          {
            topic: 'nex4up_chat_' + tok,
            event: evt,
            payload: payloadObj,
            private: false
          }
        ]
      }),
      muteHttpExceptions: true
    });
    const code = res.getResponseCode();
    if (code < 200 || code >= 300) {
      Logger.log('⚠️ _sbS2BroadcastEvent(' + evt + ') HTTP ' + code + ': ' + String(res.getContentText() || '').slice(0, 180));
    }
    return { ok: code >= 200 && code < 300, status: code };
  } catch (e) {
    Logger.log('⚠️ _sbS2BroadcastEvent error: ' + e.message);
    return { ok: false, error: e.message };
  }
}

function _sbS2ResolveMethodKey(paymentMethodRaw) {
  const pmLow = String(paymentMethodRaw || '').toLowerCase();
  if (pmLow.indexOf('sociabuzz') !== -1) return 'sociabuzz';
  if (pmLow.indexOf('touch') !== -1 || pmLow.indexOf('tng') !== -1) return 'tng';
  if (pmLow.indexOf('shopee') !== -1) return 'shopee';
  return 'mae';
}

function _sbS2SanitizeOrderPayload(orderObj) {
  const out = {};
  if (!orderObj || typeof orderObj !== 'object') return out;
  const keys = Object.keys(orderObj);
  for (let i = 0; i < keys.length; i++) {
    const k = keys[i];
    if (_SB_S2_ADMIN_ONLY_KEYS[String(k).trim().toLowerCase()]) continue;
    out[k] = orderObj[k];
  }
  return out;
}

function _sbS2BuildOrderRow(enrichedOrder) {
  const safeOrder = _sbS2SanitizeOrderPayload(enrichedOrder);
  const oid = String(safeOrder['Order ID'] || '').trim();
  const email = String(safeOrder['Email'] || '').trim().toLowerCase();
  const payStatus = String(safeOrder['Payment Status'] || '').trim();
  const fulfilStatus = String(safeOrder['Fulfilment Status'] || '').trim();
  const custStatus = String(safeOrder._customerStatus || payStatus || '').trim();
  const pm = String(safeOrder['Payment Method'] || '').trim();
  const receiptNum = String(safeOrder['Receipt Number'] || '').trim();
  const receiptUrl = String(safeOrder['Receipt URL'] || '').trim();
  const qPos = safeOrder._queuePosition !== undefined && safeOrder._queuePosition !== null
    ? parseInt(safeOrder._queuePosition, 10)
    : null;

  return {
    order_id: oid,
    customer_email: email,
    customer_name: String(safeOrder['Customer Name'] || '').trim().slice(0, 120),
    payment_status: payStatus,
    fulfilment_status: fulfilStatus,
    customer_status: custStatus,
    order_tab: String(safeOrder._tab || 'All').trim(),
    total_rm: parseFloat(safeOrder['Total (RM)']) || 0,
    payment_method: pm,
    method_key: _sbS2ResolveMethodKey(pm),
    items_summary: String(safeOrder['Items'] || '').slice(0, 1000),
    has_receipt: !!(receiptNum || receiptUrl),
    tracking_number: String(safeOrder['Tracking Number'] || '').trim().slice(0, 120),
    tracking_url: String(safeOrder['Tracking URL'] || '').trim().slice(0, 500),
    queue_position: isNaN(qPos) ? null : qPos,
    created_at: _sbChatSheetDateToIso(safeOrder['Date']),
    order_payload: safeOrder
  };
}

function _sbS2SanitizePublicGames(gamesArr) {
  if (!Array.isArray(gamesArr)) return [];
  const out = [];
  for (let i = 0; i < gamesArr.length; i++) {
    const g = gamesArr[i];
    if (!g || typeof g !== 'object') continue;
    const copy = Object.assign({}, g);
    delete copy.cost;
    if (Array.isArray(copy.variants)) {
      copy.variants = copy.variants.map(function(v) {
        if (!v || typeof v !== 'object') return v;
        const vc = Object.assign({}, v);
        delete vc.cost;
        return vc;
      });
    }
    out.push(copy);
  }
  return out;
}

function _sbS2PushStorefrontCache(bootstrapObj) {
  try {
    if (!bootstrapObj || !Array.isArray(bootstrapObj.games)) return { ok: false, reason: 'Invalid bootstrap payload' };
    const cleanPayload = {
      games: _sbS2SanitizePublicGames(bootstrapObj.games || []),
      genreImages: bootstrapObj.genreImages || {},
      cmsContent: bootstrapObj.cmsContent || null,
      queueSummary: bootstrapObj.queueSummary || null,
      loyaltyConfig: bootstrapObj.loyaltyConfig || null,
      productRequirements: bootstrapObj.productRequirements || (typeof _loadAllProductRequirementsMap === 'function' ? _loadAllProductRequirementsMap(false) : null),
      robuxStock: bootstrapObj.robuxStock || (typeof getRobuxStockForCheckout === 'function' ? getRobuxStockForCheckout(0) : null)
    };
    const res = _sbChatCallRpc('nex4up_s2_service_set_store_cache', {
      p_cache_key: _SB_S2_STORE_CACHE_KEY,
      p_payload: cleanPayload
    });
    if (res.ok && res.data && res.data.ok) {
      try { CacheService.getScriptCache().put(_SB_S2_WARM_MARKER_KEY, '1', 600); } catch (_) {}
      return { ok: true };
    }
    Logger.log('⚠️ _sbS2PushStorefrontCache HTTP ' + res.status + ': ' + String(res.raw || res.error || '').slice(0, 180));
    return { ok: false, status: res.status };
  } catch (e) {
    Logger.log('⚠️ _sbS2PushStorefrontCache error: ' + e.message);
    return { ok: false, error: e.message };
  }
}

function _sbS2MaybeWarmStoreCache(bootstrapObj) {
  if (_sbS2RefreshingStore) return;
  try {
    const marker = CacheService.getScriptCache().get(_SB_S2_WARM_MARKER_KEY);
    if (marker === '1') return;
    _sbS2RefreshingStore = true;
    _sbS2PushStorefrontCache(bootstrapObj);
  } catch (_) {
  } finally {
    _sbS2RefreshingStore = false;
  }
}

function _sbS2MarkStoreCacheDirtyAndRefresh() {
  if (_sbS2RefreshingStore) return { ok: false, skipped: 'reentrant' };
  _sbS2RefreshingStore = true;
  try {
    try { CacheService.getScriptCache().remove(_SB_S2_WARM_MARKER_KEY); } catch (_) {}
    const freshBoot = {
      games: (typeof getGamesData === 'function' ? getGamesData() : []),
      genreImages: (typeof getGenreImages === 'function' ? getGenreImages() : {}),
      cmsContent: (typeof getPublicCmsContent === 'function' ? getPublicCmsContent(false) : null),
      queueSummary: (typeof getPublicQueueSummary === 'function' ? getPublicQueueSummary(false) : null),
      loyaltyConfig: (typeof getPublicLoyaltyConfig === 'function' ? getPublicLoyaltyConfig(false) : null),
      productRequirements: (typeof _loadAllProductRequirementsMap === 'function' ? _loadAllProductRequirementsMap(false) : null),
      robuxStock: (typeof getRobuxStockForCheckout === 'function' ? getRobuxStockForCheckout(0) : null)
    };
    return _sbS2PushStorefrontCache(freshBoot);
  } catch (e) {
    Logger.log('⚠️ _sbS2MarkStoreCacheDirtyAndRefresh error: ' + e.message);
    return { ok: false, error: e.message };
  } finally {
    _sbS2RefreshingStore = false;
  }
}

function _sbS2SyncOrderByIdAndBroadcast(orderId, customerEmailOpt) {
  try {
    try { if (typeof SpreadsheetApp !== 'undefined' && SpreadsheetApp.flush) SpreadsheetApp.flush(); } catch (_) {}
    const targetOid = String(orderId || '').trim();
    if (!targetOid) return { ok: false, reason: 'Missing orderId' };

    let email = String(customerEmailOpt || '').trim().toLowerCase();
    let rawOrder = null;
    if (typeof getOrdersData === 'function') {
      const allOrders = getOrdersData() || [];
      for (let i = 0; i < allOrders.length; i++) {
        if (String(allOrders[i]['Order ID'] || '').trim().toUpperCase() === targetOid.toUpperCase()) {
          rawOrder = allOrders[i];
          if (!email) email = String(allOrders[i]['Email'] || '').trim().toLowerCase();
          break;
        }
      }
    }

    let matchedOrder = null;
    if (rawOrder) {
      const rawPay = String(rawOrder['Payment Status'] || 'Pending').trim();
      const hasRec = !!(String(rawOrder['Receipt Number'] || '').trim() || String(rawOrder['Receipt URL'] || '').trim());
      const normPay = (hasRec && (rawPay === 'Awaiting Payment' || rawPay === 'Pending' || !rawPay))
        ? 'Awaiting Verification'
        : rawPay;
      if (normPay === 'Awaiting Payment' || normPay === 'Awaiting Verification' || normPay === 'Pending' || normPay === 'Cancelled') {
        matchedOrder = Object.assign({}, rawOrder, {
          'Payment Status': normPay,
          _tab: normPay === 'Awaiting Payment' ? 'To Pay' : (normPay === 'Cancelled' ? 'All' : 'To Ship'),
          _customerStatus: normPay === 'Awaiting Payment' ? 'Awaiting Payment' : (normPay === 'Cancelled' ? 'Cancelled' : 'Payment Verifying')
        });
      }
    }

    if (!matchedOrder && email && typeof getMyOrdersData === 'function') {
      try {
        const myRes = getMyOrdersData(email);
        if (myRes && myRes.success && Array.isArray(myRes.orders)) {
          for (let i = 0; i < myRes.orders.length; i++) {
            if (String(myRes.orders[i]['Order ID'] || '').trim().toUpperCase() === targetOid.toUpperCase()) {
              matchedOrder = myRes.orders[i];
              break;
            }
          }
        }
      } catch (myErr) {
        Logger.log('⚠️ _sbS2SyncOrderByIdAndBroadcast getMyOrdersData warning: ' + myErr.message);
      }
    }

    // Fallback to rawOrder so Admin sync NEVER aborts silently even on guest or Paid orders without customer enrichment
    if (!matchedOrder && rawOrder) {
      const rp = String(rawOrder['Payment Status'] || 'Pending').trim();
      const rf = String(rawOrder['Fulfilment Status'] || '').trim();
      const derivedCust = rf === 'Delivered' ? 'Completed' : (rf === 'Shipped' ? 'Shipped' : (rp === 'Paid' ? 'Paid — Awaiting Shipment' : rp));
      const derivedTab = rf === 'Delivered' ? 'Completed' : (rf === 'Shipped' ? 'To Receive' : (rp === 'Paid' ? 'To Ship' : 'All'));
      matchedOrder = Object.assign({ _customerStatus: derivedCust, _tab: derivedTab }, rawOrder);
    }
    if (!matchedOrder) return { ok: false, reason: 'Order not found' };

    const recNumCheck = String(matchedOrder['Receipt Number'] || '').trim();
    const recUrlCheck = String(matchedOrder['Receipt URL'] || '').trim();
    const mPay = String(matchedOrder['Payment Status'] || '').trim();
    if ((recNumCheck || recUrlCheck) && (mPay === 'Awaiting Payment' || mPay === 'Pending' || !mPay)) {
      matchedOrder = Object.assign({}, matchedOrder, {
        'Payment Status': 'Awaiting Verification',
        _tab: 'To Ship',
        _customerStatus: 'Payment Verifying'
      });
    }

    const rowObj = _sbS2BuildOrderRow(matchedOrder);
    const upRes = _sbChatCallRpc('nex4up_s2_service_upsert_order', { p_order: rowObj });
    const s2Upserted = !!(upRes.ok && upRes.data && upRes.data.ok);
    if (s2Upserted && upRes.data.chat_token) {
      _sbS2BroadcastEvent(upRes.data.chat_token, 'order_updated', {
        order_id: rowObj.order_id,
        customer_status: rowObj.customer_status,
        payment_status: rowObj.payment_status,
        fulfilment_status: rowObj.fulfilment_status,
        tracking_number: rowObj.tracking_number,
        tracking_url: rowObj.tracking_url,
        order_payload: rowObj.order_payload
      });
    }

    // Always sync Admin table & broadcast unconditionally — NEVER gate Admin sync on customer chat_token
    let s4Ok = false;
    if (typeof _sbS4SyncAdminOrderByIdAndBroadcast === 'function') {
      const s4Tag = (rowObj.payment_status === 'Awaiting Verification') ? 'skip_dash' : null;
      const s4Res = _sbS4SyncAdminOrderByIdAndBroadcast(targetOid, s4Tag, matchedOrder);
      s4Ok = !!(s4Res && s4Res.ok);
    }

    const ptsUsed = parseInt(matchedOrder['Points Used'], 10) || 0;
    const shouldSyncPts = ptsUsed > 0 || rowObj.payment_status === 'Paid' || rowObj.payment_status === 'Cancelled' || rowObj.payment_status === 'Refunded';
    if (shouldSyncPts && typeof _sbS5UpsertCustomerState === 'function' && rowObj.customer_email && typeof getCustomerPoints === 'function') {
      try {
        _sbS5UpsertCustomerState(rowObj.customer_email, { pointsBalance: parseInt(getCustomerPoints(rowObj.customer_email), 10) || 0 }, true);
      } catch (_) {}
    }
    if (typeof _sbS5InvalidateAdminCache === 'function') {
      try {
        if ((parseInt(matchedOrder['Robux Required'], 10) || 0) > 0 || String(matchedOrder['Items'] || '').toLowerCase().indexOf('robux') !== -1) {
          _sbS5InvalidateAdminCache('robux_inventory_%');
        }
      } catch (_) {}
    }
    if (s2Upserted || s4Ok) {
      return { ok: true, orderId: rowObj.order_id };
    }
    return { ok: false, status: upRes.status };
  } catch (e) {
    Logger.log('⚠️ _sbS2SyncOrderByIdAndBroadcast error: ' + e.message);
    return { ok: false, error: e.message };
  }
}

function _sbS2ClassifyNotification(type, title, message, targetTab) {
  if (typeof classifyNotificationCategory === 'function') {
    return classifyNotificationCategory(type, title, message, targetTab);
  }
  return 'system';
}

function _sbS2PushNotificationAndBroadcast(email, notifId, type, title, message, targetTab, createdAtIso) {
  try {
    const cleanEmail = String(email || '').trim().toLowerCase();
    const nid = String(notifId || '').trim();
    if (!cleanEmail || !nid) return { ok: false, reason: 'Missing email or notifId' };

    const cat = _sbS2ClassifyNotification(type, title, message, targetTab);
    const rpcRes = _sbChatCallRpc('nex4up_s2_service_insert_notification', {
      p_notif: {
        notif_id: nid,
        customer_email: cleanEmail,
        notif_type: String(type || 'SYSTEM'),
        category: cat,
        title: String(title || 'NEX4UP'),
        message: String(message || ''),
        target_tab: String(targetTab || 'account'),
        is_read: false,
        created_at: createdAtIso || new Date().toISOString()
      }
    });

    if (rpcRes.ok && rpcRes.data && rpcRes.data.ok && rpcRes.data.chat_token && rpcRes.data.notification) {
      _sbS2BroadcastEvent(rpcRes.data.chat_token, 'new_notification', rpcRes.data.notification);
      return { ok: true, notifId: nid };
    }
    return { ok: false, status: rpcRes.status };
  } catch (e) {
    Logger.log('⚠️ _sbS2PushNotificationAndBroadcast error: ' + e.message);
    return { ok: false, error: e.message };
  }
}

/**
 * Customer RPC bootstrap for authenticated users (Stage 2):
 * 1) Strictly verifies NEX4UP sessionToken.
 * 2) Ensures registered Supabase stream thread -> obtains per-user token.
 * 3) Backfills customer's existing Orders and Notifications from Sheets -> Supabase.
 */
function getCustomerStage2Bootstrap(customerEmail, sessionToken) {
  try {
    const cleanEmail = String(customerEmail || '').trim().toLowerCase();
    if (!cleanEmail || !_verifyCustomerSession(cleanEmail, sessionToken)) {
      return { success: false, message: 'Session verification required.' };
    }

    let custName = '';
    try {
      const cust = getCustomerByEmail(cleanEmail);
      if (cust && cust.name) custName = String(cust.name || '').trim();
    } catch (_) {}

    const ensureRes = _sbChatCallRpc('nex4up_chat_service_ensure_thread', {
      p_email: cleanEmail,
      p_name: custName,
      p_is_registered: true
    });
    if (!ensureRes.ok || !ensureRes.data || !ensureRes.data.ok || !ensureRes.data.chat_token) {
      return { success: false, message: 'Live stream service temporarily unavailable.' };
    }
    const chatToken = String(ensureRes.data.chat_token);

    let ordersSynced = 0;
    try {
      if (typeof getMyOrdersData === 'function') {
        const ordRes = getMyOrdersData(cleanEmail);
        if (ordRes && ordRes.success && Array.isArray(ordRes.orders) && ordRes.orders.length > 0) {
          const mappedOrders = ordRes.orders.slice(-150).map(_sbS2BuildOrderRow);
          const bfOrdRes = _sbChatCallRpc('nex4up_s2_service_backfill_orders', {
            p_email: cleanEmail,
            p_orders: mappedOrders
          });
          if (bfOrdRes.ok && bfOrdRes.data && bfOrdRes.data.ok) {
            ordersSynced = parseInt(bfOrdRes.data.synced, 10) || 0;
          }
        }
      }
    } catch (ordErr) {
      Logger.log('⚠️ Stage 2 order backfill warning: ' + ordErr.message);
    }

    let notifsSynced = 0;
    try {
      const ss = SpreadsheetApp.openById(SHEET_ID);
      const sheetName = (typeof NOTIFICATIONS_SHEET_NAME !== 'undefined' && NOTIFICATIONS_SHEET_NAME)
        ? NOTIFICATIONS_SHEET_NAME
        : 'Notifications';
      const nSheet = ss.getSheetByName(sheetName);
      if (nSheet && nSheet.getLastRow() > 1) {
        const nData = nSheet.getDataRange().getValues();
        const mappedNotifs = [];
        for (let i = 1; i < nData.length; i++) {
          if (String(nData[i][1] || '').trim().toLowerCase() !== cleanEmail) continue;
          const nid = String(nData[i][0] || '').trim() || ('NTF-SHEET-' + i + '-' + cleanEmail.slice(0, 10));
          const nType = String(nData[i][2] || 'SYSTEM').trim();
          const nTitle = String(nData[i][3] || 'NEX4UP').trim();
          const nMsg = String(nData[i][4] || '');
          const nTab = String(nData[i][5] || 'account').trim();
          const isRead = String(nData[i][6] || '').trim().toLowerCase() === 'yes';
          mappedNotifs.push({
            notif_id: nid,
            notif_type: nType,
            category: _sbS2ClassifyNotification(nType, nTitle, nMsg, nTab),
            title: nTitle,
            message: nMsg,
            target_tab: nTab,
            is_read: isRead,
            created_at: _sbChatSheetDateToIso(nData[i][7])
          });
        }
        if (mappedNotifs.length > 0) {
          const bfNtfRes = _sbChatCallRpc('nex4up_s2_service_backfill_notifications', {
            p_email: cleanEmail,
            p_rows: mappedNotifs.slice(-100)
          });
          if (bfNtfRes.ok && bfNtfRes.data && bfNtfRes.data.ok) {
            notifsSynced = parseInt(bfNtfRes.data.inserted, 10) || 0;
          }
        }
      }
    } catch (ntfErr) {
      Logger.log('⚠️ Stage 2 notif backfill warning: ' + ntfErr.message);
    }

    return {
      success: true,
      email: cleanEmail,
      chatToken: chatToken,
      ordersSynced: ordersSynced,
      notifsSynced: notifsSynced
    };
  } catch (e) {
    Logger.log('getCustomerStage2Bootstrap error: ' + e.message);
    return { success: false, message: 'Unable to initialize live sync right now.' };
  }
}
