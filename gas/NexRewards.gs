// ============================================================
// 🏆 NEX4UP 5-TIER NEX POINTS & REWARDS ECOSYSTEM
// Phase 5 Backend module for Nex4UpStore (Google Apps Script + Sheets)
// ============================================================

const LOYALTY_CONFIG_SHEET = 'LoyaltyConfig';
const LOYALTY_CACHE_KEY = 'nex4up_loyalty_cfg_v1';
const LOYALTY_CACHE_TTL = 120;

const LOYALTY_CONFIG_HEADERS = [
  'Tier Key',
  'Tier Label',
  'Min Points',
  'Bonus Multiplier',
  'Tier Frame ID',
  'Perk Summary',
  'Color Hex',
  'Icon Class',
  'Updated At'
];

const _NR_REWARD_OPTIONS = {
  100: { pointsCost: 100, rmValue: 1, label: 'RM 1.00 Store Voucher' },
  500: { pointsCost: 500, rmValue: 5, label: 'RM 5.00 Store Voucher' },
  1000: { pointsCost: 1000, rmValue: 10, label: 'RM 10.00 Store Voucher' }
};

function _nrNowStr() {
  return Utilities.formatDate(new Date(), Session.getScriptTimeZone(), 'yyyy-MM-dd HH:mm:ss');
}

function _nrDefaultTiers(nowStr) {
  return [
    {
      key: 'starter',
      label: 'Starter',
      minXp: 0,
      multiplier: 1.0,
      frameId: 'frame_default',
      perk: '100 Pts = RM 1.00 Store Credit + Default Frame',
      color: '#91A0B5',
      icon: 'fa-seedling',
      updatedAt: nowStr || ''
    },
    {
      key: 'bronze',
      label: 'Bronze',
      minXp: 100,
      multiplier: 1.05,
      frameId: 'frame_neon',
      perk: '+5% Bonus Points on Verified Orders + Bronze Badge',
      color: '#cd7f32',
      icon: 'fa-shield-alt',
      updatedAt: nowStr || ''
    },
    {
      key: 'silver',
      label: 'Silver',
      minXp: 500,
      multiplier: 1.10,
      frameId: 'frame_premium',
      perk: '+10% Bonus Points + Premium Frame Milestone',
      color: '#cbd5e1',
      icon: 'fa-medal',
      updatedAt: nowStr || ''
    },
    {
      key: 'gold',
      label: 'Gold',
      minXp: 1500,
      multiplier: 1.15,
      frameId: 'frame_galaxy',
      perk: '+15% Bonus Points + Priority Queue Support',
      color: '#E8C568',
      icon: 'fa-crown',
      updatedAt: nowStr || ''
    },
    {
      key: 'diamond',
      label: 'Diamond',
      minXp: 3000,
      multiplier: 1.25,
      frameId: 'frame_vip',
      perk: '+25% Bonus Points + Exclusive VIP Mythic Frame',
      color: '#56B9E9',
      icon: 'fa-gem',
      updatedAt: nowStr || ''
    }
  ];
}

function _nrClearCache() {
  try {
    CacheService.getScriptCache().remove(LOYALTY_CACHE_KEY);
    if (typeof _sbS2MarkStoreCacheDirtyAndRefresh === 'function') _sbS2MarkStoreCacheDirtyAndRefresh();
  } catch (e) {}
}

function _nrHeaderMap(sheet) {
  const lastCol = Math.max(1, sheet.getLastColumn());
  const headers = sheet.getRange(1, 1, 1, lastCol).getValues()[0];
  const map = {};
  for (let c = 0; c < headers.length; c++) {
    const k = String(headers[c] || '').trim();
    if (k) map[k] = c;
  }
  return map;
}

function _nrTierToRow(t) {
  return [
    String(t.key || ''),
    String(t.label || ''),
    parseInt(t.minXp, 10) || 0,
    parseFloat(t.multiplier) || 1.0,
    String(t.frameId || 'frame_default'),
    String(t.perk || ''),
    String(t.color || '#E8C568'),
    String(t.icon || 'fa-crown'),
    String(t.updatedAt || _nrNowStr())
  ];
}

function setupNexRewardsSheets() {
  const ss = SpreadsheetApp.openById(SHEET_ID);
  let sh = ss.getSheetByName(LOYALTY_CONFIG_SHEET);
  if (!sh) {
    sh = ss.insertSheet(LOYALTY_CONFIG_SHEET);
  }
  if (sh.getLastRow() === 0) {
    sh.appendRow(LOYALTY_CONFIG_HEADERS);
    sh.getRange(1, 1, 1, LOYALTY_CONFIG_HEADERS.length).setFontWeight('bold');
    sh.setFrozenRows(1);
    const seeds = _nrDefaultTiers(_nrNowStr()).map(_nrTierToRow);
    sh.getRange(2, 1, seeds.length, LOYALTY_CONFIG_HEADERS.length).setValues(seeds);
    _nrClearCache();
  }
  return sh;
}

function _nrLoadTiersFromSheet() {
  const ss = SpreadsheetApp.openById(SHEET_ID);
  const sh = ss.getSheetByName(LOYALTY_CONFIG_SHEET);
  const defaults = _nrDefaultTiers(_nrNowStr());
  if (!sh || sh.getLastRow() < 2) return defaults;

  const hMap = _nrHeaderMap(sh);
  const rows = sh.getDataRange().getValues();
  const byKey = {};
  for (let i = 1; i < rows.length; i++) {
    const r = rows[i];
    const k = String(r[hMap['Tier Key'] !== undefined ? hMap['Tier Key'] : 0] || '').trim().toLowerCase();
    if (!k) continue;
    byKey[k] = {
      key: k,
      label: String(r[hMap['Tier Label'] !== undefined ? hMap['Tier Label'] : 1] || k).trim(),
      minXp: Math.max(0, parseInt(r[hMap['Min Points'] !== undefined ? hMap['Min Points'] : 2], 10) || 0),
      multiplier: Math.max(1.0, parseFloat(r[hMap['Bonus Multiplier'] !== undefined ? hMap['Bonus Multiplier'] : 3]) || 1.0),
      frameId: String(r[hMap['Tier Frame ID'] !== undefined ? hMap['Tier Frame ID'] : 4] || 'frame_default').trim(),
      perk: String(r[hMap['Perk Summary'] !== undefined ? hMap['Perk Summary'] : 5] || '').trim(),
      color: String(r[hMap['Color Hex'] !== undefined ? hMap['Color Hex'] : 6] || '#E8C568').trim(),
      icon: String(r[hMap['Icon Class'] !== undefined ? hMap['Icon Class'] : 7] || 'fa-crown').trim(),
      updatedAt: String(r[hMap['Updated At'] !== undefined ? hMap['Updated At'] : 8] || '').trim()
    };
  }

  const ordered = [];
  for (let d = 0; d < defaults.length; d++) {
    ordered.push(byKey[defaults[d].key] || defaults[d]);
  }
  return ordered;
}

function getPublicLoyaltyConfig(forceFresh) {
  try {
    const cache = CacheService.getScriptCache();
    if (!forceFresh) {
      const cached = cache.get(LOYALTY_CACHE_KEY);
      if (cached) {
        try { return JSON.parse(cached); } catch (e) {}
      }
    }
    const tiers = _nrLoadTiersFromSheet();
    const res = {
      success: true,
      tiers: tiers,
      earnRules: {
        pointsPerRm: 1,
        reviewBonusPoints: 5,
        redeemPointsPerRm: 100
      }
    };
    try {
      cache.put(LOYALTY_CACHE_KEY, JSON.stringify(res), LOYALTY_CACHE_TTL);
    } catch (e) {}
    return res;
  } catch (e) {
    return {
      success: true,
      tiers: _nrDefaultTiers(''),
      earnRules: { pointsPerRm: 1, reviewBonusPoints: 5, redeemPointsPerRm: 100 }
    };
  }
}

function _nrValidateTiersInput(tiersInput) {
  if (!Array.isArray(tiersInput) || tiersInput.length !== 5) {
    return { valid: false, message: 'Exactly 5 tiers (Starter through Diamond) are required.' };
  }
  const defaults = _nrDefaultTiers(_nrNowStr());
  const byKey = {};
  for (let i = 0; i < tiersInput.length; i++) {
    const item = tiersInput[i] || {};
    const k = String(item.key || '').trim().toLowerCase();
    if (k) byKey[k] = item;
  }

  const normalized = [];
  for (let d = 0; d < defaults.length; d++) {
    const def = defaults[d];
    const src = byKey[def.key] || tiersInput[d] || {};
    const label = String(src.label || def.label).trim().slice(0, 32) || def.label;
    const minXp = (d === 0) ? 0 : Math.max(1, parseInt(src.minXp, 10) || def.minXp);
    const mult = parseFloat(src.multiplier);
    const safeMult = (!isNaN(mult) && mult >= 1.0 && mult <= 5.0) ? Math.round(mult * 100) / 100 : def.multiplier;
    const perk = String(src.perk !== undefined ? src.perk : def.perk).trim().slice(0, 140);
    const frameId = String(src.frameId || def.frameId).trim() || def.frameId;
    const color = /^#[0-9a-fA-F]{3,8}$/.test(String(src.color || '').trim()) ? String(src.color).trim() : def.color;
    const icon = String(src.icon || def.icon).trim() || def.icon;

    if (d > 0 && minXp <= normalized[d - 1].minXp) {
      return {
        valid: false,
        message: label + ' threshold (' + minXp + ') must be strictly higher than ' + normalized[d - 1].label + ' (' + normalized[d - 1].minXp + ').'
      };
    }

    normalized.push({
      key: def.key,
      label: label,
      minXp: minXp,
      multiplier: safeMult,
      frameId: frameId,
      perk: perk,
      color: color,
      icon: icon,
      updatedAt: _nrNowStr()
    });
  }
  return { valid: true, tiers: normalized };
}

function saveAdminLoyaltyTiers(tiersInput, adminPassword) {
  if (!verifyAdminPassword(adminPassword)) {
    return { success: false, message: 'Unauthorized: admin authentication required.' };
  }
  const check = _nrValidateTiersInput(tiersInput);
  if (!check.valid) {
    return { success: false, message: check.message };
  }

  const lock = LockService.getScriptLock();
  lock.waitLock(15000);
  try {
    const sh = setupNexRewardsSheets();
    if (sh.getLastRow() > 1) {
      sh.getRange(2, 1, sh.getLastRow() - 1, LOYALTY_CONFIG_HEADERS.length).clearContent();
    }
    const rows = check.tiers.map(_nrTierToRow);
    sh.getRange(2, 1, rows.length, LOYALTY_CONFIG_HEADERS.length).setValues(rows);
    _nrClearCache();
    if (typeof _sbS5InvalidateAdminCache === 'function') _sbS5InvalidateAdminCache('admin_referral_config');
    if (typeof _sbS2MarkStoreCacheDirtyAndRefresh === 'function') _sbS2MarkStoreCacheDirtyAndRefresh();
    return {
      success: true,
      message: '5-Tier Loyalty thresholds updated successfully.',
      tiers: check.tiers
    };
  } catch (e) {
    return { success: false, message: 'Could not save tier settings: ' + e.message };
  } finally {
    lock.releaseLock();
  }
}

function _nrParseFramesCell(rawVal) {
  if (Array.isArray(rawVal)) return rawVal.slice();
  const s = String(rawVal || '').trim();
  if (!s) return ['frame_default'];
  try {
    const parsed = JSON.parse(s);
    if (Array.isArray(parsed)) return parsed.map(String);
  } catch (e) {}
  return s.split(',').map(function (x) { return x.trim(); }).filter(Boolean);
}

function _nrSumPositiveLedgerPoints(ss, cleanEmail) {
  const sh = ss.getSheetByName('PointsLedger');
  if (!sh || sh.getLastRow() < 2) return 0;
  const hMap = _nrHeaderMap(sh);
  const emIdx = hMap['Email'] !== undefined ? hMap['Email'] : 0;
  const chgIdx = hMap['Points Change'] !== undefined ? hMap['Points Change'] : (hMap['Points'] !== undefined ? hMap['Points'] : 1);
  const rows = sh.getDataRange().getValues();
  let sum = 0;
  for (let i = 1; i < rows.length; i++) {
    if (String(rows[i][emIdx] || '').trim().toLowerCase() !== cleanEmail) continue;
    const chg = parseInt(rows[i][chgIdx], 10) || 0;
    if (chg > 0) sum += chg;
  }
  return sum;
}

function _nrFindCustomerRow(ss, cleanEmail) {
  const sh = ss.getSheetByName(CUSTOMERS_SHEET_NAME);
  if (!sh || sh.getLastRow() < 2) return null;
  const hMap = _nrHeaderMap(sh);
  const emIdx = hMap['Email'] !== undefined ? hMap['Email'] : 0;
  const ptsIdx = hMap['Points Balance'] !== undefined ? hMap['Points Balance'] : 9;
  const framesIdx = hMap['Unlocked Frames'];
  const tokIdx = hMap['Session Token'];
  const rows = sh.getDataRange().getValues();
  for (let i = 1; i < rows.length; i++) {
    if (String(rows[i][emIdx] || '').trim().toLowerCase() === cleanEmail) {
      return {
        sheet: sh,
        rowNum: i + 1,
        row: rows[i],
        hMap: hMap,
        ptsIdx: ptsIdx,
        framesIdx: framesIdx,
        tokIdx: tokIdx
      };
    }
  }
  return null;
}

function getCustomerLoyaltyStatus(email, sessionToken) {
  const cleanEmail = String(email || '').trim().toLowerCase();
  if (!cleanEmail || !sessionToken || !_verifyCustomerSession(cleanEmail, sessionToken)) {
    return { success: false, message: 'Please sign in again to load your rewards tier status.' };
  }

  const ss = SpreadsheetApp.openById(SHEET_ID);
  const custRec = _nrFindCustomerRow(ss, cleanEmail);
  if (!custRec) {
    return { success: false, message: 'Account not found.' };
  }

  const cfg = getPublicLoyaltyConfig(false);
  const tiers = cfg.tiers || _nrDefaultTiers('');
  const currentPts = Math.max(0, parseInt(custRec.row[custRec.ptsIdx], 10) || 0);
  const positiveSum = _nrSumPositiveLedgerPoints(ss, cleanEmail);
  const lifetimeEarnedPoints = Math.max(currentPts, positiveSum);

  let currentTier = tiers[0];
  for (let i = 0; i < tiers.length; i++) {
    if (lifetimeEarnedPoints >= (parseInt(tiers[i].minXp, 10) || 0)) {
      currentTier = tiers[i];
    }
  }

  // Milestone auto-unlock for Silver (frame_premium) and Diamond (frame_vip)
  let unlockedFrames = custRec.framesIdx !== undefined ? _nrParseFramesCell(custRec.row[custRec.framesIdx]) : ['frame_default'];
  if (unlockedFrames.indexOf('frame_default') === -1) unlockedFrames.unshift('frame_default');
  let framesUpdated = false;
  const silverMin = (tiers[2] && tiers[2].minXp) || 500;
  const diamondMin = (tiers[4] && tiers[4].minXp) || 3000;
  if (lifetimeEarnedPoints >= silverMin && unlockedFrames.indexOf('frame_premium') === -1) {
    unlockedFrames.push('frame_premium');
    framesUpdated = true;
  }
  if (lifetimeEarnedPoints >= diamondMin && unlockedFrames.indexOf('frame_vip') === -1) {
    unlockedFrames.push('frame_vip');
    framesUpdated = true;
  }
  if (framesUpdated && custRec.framesIdx !== undefined) {
    try {
      custRec.sheet.getRange(custRec.rowNum, custRec.framesIdx + 1).setValue(JSON.stringify(unlockedFrames));
    } catch (e) {}
  }

  const _loyOut = {
    success: true,
    pointsBalance: currentPts,
    rmEquivalent: Math.round(currentPts) * 0.01,
    lifetimeEarnedPoints: lifetimeEarnedPoints,
    currentTier: currentTier,
    tiers: tiers,
    unlockedFrames: unlockedFrames,
    rewardOptions: [_NR_REWARD_OPTIONS[100], _NR_REWARD_OPTIONS[500], _NR_REWARD_OPTIONS[1000]]
  };
  if (typeof _sbS5UpsertCustomerState === 'function') {
    _sbS5UpsertCustomerState(cleanEmail, { pointsBalance: currentPts, loyalty: _loyOut }, false);
  }
  return _loyOut;
}

function redeemPointsForRewardVoucher(email, sessionToken, pointsCost, fixedVoucherCodeOpt) {
  const cleanEmail = String(email || '').trim().toLowerCase();
  const cleanFixedCode = /^NXR(1|5|10)-[A-Z0-9]{6}$/i.test(String(fixedVoucherCodeOpt || '').trim())
    ? String(fixedVoucherCodeOpt).trim().toUpperCase()
    : '';
  const hasValidGasSess = !!(cleanEmail && sessionToken && _verifyCustomerSession(cleanEmail, sessionToken));
  let hasValidSbMirrorSess = false;
  if (!hasValidGasSess && cleanFixedCode && cleanEmail && /^[a-f0-9]{48,80}$/i.test(String(sessionToken || '').trim()) && typeof _sbChatCallRpc === 'function') {
    const sbChk = _sbChatCallRpc('nex4up_s5_get_customer_state', {
      p_email: cleanEmail,
      p_chat_token: String(sessionToken).trim()
    });
    hasValidSbMirrorSess = !!(sbChk && sbChk.ok && sbChk.data && sbChk.data.ok);
  }
  if (!cleanEmail || !sessionToken || (!hasValidGasSess && !hasValidSbMirrorSess)) {
    return { success: false, message: 'Unauthorized: please sign in again to redeem points.' };
  }

  const cost = parseInt(pointsCost, 10) || 0;
  const opt = _NR_REWARD_OPTIONS[cost];
  if (!opt) {
    return { success: false, message: 'Select a valid reward tier (100, 500, or 1,000 Points).' };
  }

  const lock = LockService.getScriptLock();
  lock.waitLock(15000);
  try {
    const ss = SpreadsheetApp.openById(SHEET_ID);
    const custRec = _nrFindCustomerRow(ss, cleanEmail);
    if (!custRec) {
      return { success: false, message: 'Customer account not found.' };
    }

    let promoSheet = ss.getSheetByName(PROMO_SHEET_NAME);
    if (!promoSheet) {
      promoSheet = ss.insertSheet(PROMO_SHEET_NAME);
    }
    const pMap = (typeof _cqEnsurePromoHeaders === 'function')
      ? _cqEnsurePromoHeaders(promoSheet)
      : _nrHeaderMap(promoSheet);

    const curPts = Math.max(0, parseInt(custRec.row[custRec.ptsIdx], 10) || 0);
    if (cleanFixedCode && promoSheet.getLastRow() >= 2 && pMap['Code'] !== undefined) {
      const existingPromos = promoSheet.getDataRange().getValues();
      for (let pi = 1; pi < existingPromos.length; pi++) {
        if (String(existingPromos[pi][pMap['Code']] || '').trim().toUpperCase() === cleanFixedCode) {
          return {
            success: true,
            duplicateMirror: true,
            code: cleanFixedCode,
            discountValue: opt.rmValue,
            pointsCost: cost,
            newPointsBalance: curPts,
            message: 'Redeemed! Your RM ' + opt.rmValue.toFixed(2) + ' voucher code is ' + cleanFixedCode
          };
        }
      }
    }

    if (curPts < cost) {
      return {
        success: false,
        message: 'Insufficient NEX Points (need ' + cost + ' Pts, available ' + curPts + ' Pts).'
      };
    }

    const newPts = curPts - cost;
    custRec.sheet.getRange(custRec.rowNum, custRec.ptsIdx + 1).setValue(newPts);

    const voucherCode = cleanFixedCode || ('NXR' + opt.rmValue + '-' + Utilities.getUuid().replace(/-/g, '').substring(0, 6).toUpperCase());
    const nowStr = _nrNowStr();

    // Append negative entry to PointsLedger
    let ledgerSheet = ss.getSheetByName('PointsLedger');
    if (!ledgerSheet) {
      ledgerSheet = ss.insertSheet('PointsLedger');
      ledgerSheet.appendRow(['Email', 'Points Change', 'Reason', 'Order ID', 'Date']);
    }
    const lMap = _nrHeaderMap(ledgerSheet);
    const lCols = Math.max(5, Object.keys(lMap).length);
    const lRow = new Array(lCols).fill('');
    lRow[lMap['Email'] !== undefined ? lMap['Email'] : 0] = cleanEmail;
    lRow[lMap['Points Change'] !== undefined ? lMap['Points Change'] : (lMap['Points'] !== undefined ? lMap['Points'] : 1)] = -cost;
    lRow[lMap['Reason'] !== undefined ? lMap['Reason'] : 2] = 'Redeemed RM ' + opt.rmValue.toFixed(2) + ' Reward Voucher (' + voucherCode + ')';
    lRow[lMap['Order ID'] !== undefined ? lMap['Order ID'] : 3] = voucherCode;
    lRow[lMap['Date'] !== undefined ? lMap['Date'] : 4] = nowStr;
    ledgerSheet.appendRow(lRow);

    // Insert personal single-use fixed RM voucher into PromoCodes
    const expDate = new Date(Date.now() + 90 * 24 * 60 * 60 * 1000);
    const expStr = Utilities.formatDate(expDate, Session.getScriptTimeZone(), 'yyyy-MM-dd');
    const pRowLen = Math.max(12, Object.keys(pMap).length);
    const pRow = new Array(pRowLen).fill('');
    if (pMap['Code'] !== undefined) pRow[pMap['Code']] = voucherCode;
    if (pMap['Discount Type'] !== undefined) pRow[pMap['Discount Type']] = 'fixed';
    if (pMap['Discount Value'] !== undefined) pRow[pMap['Discount Value']] = opt.rmValue;
    if (pMap['Min Order Amount'] !== undefined) pRow[pMap['Min Order Amount']] = opt.rmValue;
    if (pMap['Max Per Customer'] !== undefined) pRow[pMap['Max Per Customer']] = 1;
    if (pMap['Expiry Date'] !== undefined) pRow[pMap['Expiry Date']] = expStr;
    if (pMap['Usage Limit'] !== undefined) pRow[pMap['Usage Limit']] = 1;
    if (pMap['Used Count'] !== undefined) pRow[pMap['Used Count']] = 0;
    if (pMap['Audience Type'] !== undefined) pRow[pMap['Audience Type']] = 'specific_users';
    if (pMap['Allowed Users'] !== undefined) pRow[pMap['Allowed Users']] = cleanEmail;
    if (pMap['Description'] !== undefined) pRow[pMap['Description']] = 'NEX Points Reward (RM ' + opt.rmValue.toFixed(2) + ' Off)';
    if (pMap['Updated At'] !== undefined) pRow[pMap['Updated At']] = nowStr;
    promoSheet.appendRow(pRow);
    if (typeof _sbS5InvalidateAdminCache === 'function') _sbS5InvalidateAdminCache('admin_promos');
    if (!cleanFixedCode && typeof _sbS5UpsertCustomerState === 'function') {
      const _patch5 = { pointsBalance: newPts };
      try {
        if (typeof getCustomerWalletAndVouchers === 'function') {
          const _walRes = getCustomerWalletAndVouchers(cleanEmail, sessionToken);
          if (_walRes && _walRes.success) _patch5.wallet = _walRes;
        }
      } catch (_) {}
      _sbS5UpsertCustomerState(cleanEmail, _patch5, true);
    }

    return {
      success: true,
      code: voucherCode,
      discountValue: opt.rmValue,
      pointsCost: cost,
      newPointsBalance: newPts,
      expiryDate: expStr,
      message: 'Redeemed! Your RM ' + opt.rmValue.toFixed(2) + ' voucher code is ' + voucherCode
    };
  } catch (e) {
    return { success: false, message: 'Could not redeem reward voucher: ' + e.message };
  } finally {
    lock.releaseLock();
  }
}
