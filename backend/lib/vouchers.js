// Voucher logic — generation, validation, redeem.
// Code format: SL-XXXX-XXXX (9 chars + prefix), alphanumeric, no
// confusing chars (no 0/O, 1/I). Same shape as the OpenNDS community roll.
'use strict';
const crypto = require('crypto');

const ALPHABET = '23456789ABCDEFGHJKLMNPQRSTUVWXYZ'; // no 0,1,O,I

function randomCode() {
  const b = crypto.randomBytes(8);
  let s = '';
  for (let i = 0; i < 8; i++) s += ALPHABET[b[i] % ALPHABET.length];
  return `SL-${s.slice(0, 4)}-${s.slice(4)}`;
}

// Plans — price in BDT, speed in kbit/s, duration in seconds.
// Edit these to match what you actually sell.
const PLANS = {
  '1h-5mbps':   { label: '1 Hour — 5 Mbps',  price: 10,  downKbps: 5120,  upKbps: 2048, durationSec: 3600,      dataMB: 0 },
  '6h-5mbps':   { label: '6 Hours — 5 Mbps', price: 20,  downKbps: 5120,  upKbps: 2048, durationSec: 6 * 3600,  dataMB: 0 },
  '1d-10mbps':  { label: '1 Day — 10 Mbps',  price: 30,  downKbps: 10240, upKbps: 5120, durationSec: 86400,     dataMB: 0 },
  '7d-10mbps':  { label: '7 Days — 10 Mbps', price: 100, downKbps: 10240, upKbps: 5120, durationSec: 7 * 86400, dataMB: 0 },
  '30d-10mbps': { label: '30 Days — 10 Mbps', price: 300, downKbps: 10240, upKbps: 5120, durationSec: 30 * 86400, dataMB: 0 },
  '1d-5mbps-2gb': { label: '1 Day — 5 Mbps — 2 GB', price: 25, downKbps: 5120, upKbps: 2048, durationSec: 86400, dataMB: 2048 },
};

function makeVoucher(planId, db) {
  const plan = PLANS[planId];
  if (!plan) throw new Error('unknown plan: ' + planId);
  let code;
  do { code = randomCode(); } while (db.vouchers.find(v => v.code === code));
  const v = {
    code,
    plan: planId,
    planLabel: plan.label,
    price: plan.price,
    downKbps: plan.downKbps,
    upKbps: plan.upKbps,
    durationSec: plan.durationSec,
    dataMB: plan.dataMB,
    status: 'unused',
    createdAt: new Date().toISOString(),
    firstUsedAt: null,
    expiresAt: null,
    mac: null,
    routerId: null,
    usedByIp: null,
    downBytes: 0,
    upBytes: 0,
  };
  db.vouchers.push(v);
  return v;
}

// Validate a code for a given client. Returns {ok, reason?, voucher?}
// Reasons are shown on the portal, so keep them short and Bangla-friendly.
function validate(code, mac, db, maxDevices = 1) {
  const clean = String(code || '').trim().toUpperCase();
  if (!/^[A-Z0-9-]{9,13}$/.test(clean)) return { ok: false, reason: 'invalid_format' };
  const v = db.vouchers.find(x => x.code === clean);
  if (!v) return { ok: false, reason: 'not_found' };
  const now = Date.now();
  if (v.status === 'expired') return { ok: false, reason: 'expired' };
  if (v.status === 'active' && v.expiresAt && now > new Date(v.expiresAt).getTime()) {
    v.status = 'expired';
    return { ok: false, reason: 'expired' };
  }
  // MAC binding: first use locks the voucher to that device.
  if (v.mac && maxDevices > 0 && v.mac.toLowerCase() !== String(mac || '').toLowerCase()) {
    return { ok: false, reason: 'already_used_other_device' };
  }
  return { ok: true, voucher: v };
}

function redeem(v, mac, ip, routerId) {
  const now = new Date();
  if (!v.firstUsedAt) {
    v.firstUsedAt = now.toISOString();
    v.expiresAt = new Date(now.getTime() + v.durationSec * 1000).toISOString();
    v.mac = mac || null;
    v.usedByIp = ip || null;
    v.routerId = routerId || null;
  }
  v.status = 'active';
  return v;
}

module.exports = { PLANS, randomCode, makeVoucher, validate, redeem };
