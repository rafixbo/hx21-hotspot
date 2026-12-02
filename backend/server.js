// HX21 Hotspot — LOCAL backend. Zero npm dependencies, Node 18+.
//   node server.js
// Local only: run on your PC / Pi on the same LAN as the HX21.
// Serves: captive portal (OpenNDS FAS Level 1), admin API + dashboard,
// router heartbeat, voucher + payment + earnings storage (JSON file).
// FASKEY: set it in .env, OR leave it empty and let the router auto-pair
// via POST /api/setup/pair (LAN only, first time only). No Heroku/cloud.
'use strict';
const http = require('http');
const os = require('os');
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const { load, save } = require('./lib/db');
const { PLANS, makeVoucher, validate, redeem } = require('./lib/vouchers');
const { decodeFas, makeTok, buildAuthUrl } = require('./lib/fas');
const telegram = require('./lib/telegram');

// ---- env (.env file in this folder, or real env vars) ----
function loadEnv() {
  const p = path.join(__dirname, '.env');
  if (fs.existsSync(p)) {
    for (const line of fs.readFileSync(p, 'utf8').split('\n')) {
      const t = line.trim();
      if (!t || t.startsWith('#')) continue;
      const i = t.indexOf('=');
      if (i > 0 && !process.env[t.slice(0, i)]) process.env[t.slice(0, i)] = t.slice(i + 1).trim();
    }
  }
}
loadEnv();
const CFG = {
  port: Number(process.env.PORT || 3000),
  host: process.env.CLOUD_HOST || 'localhost',
  // Empty / CHANGE_ME = auto-pair mode: router generates a key on install
  // and POSTs it to /api/setup/pair (LAN only). Env wins if it is set.
  faskey: (process.env.FASKEY && process.env.FASKEY !== 'CHANGE_ME') ? process.env.FASKEY : '',
  adminUser: process.env.ADMIN_USER || 'admin',
  adminPass: process.env.ADMIN_PASS || 'admin123',
  jwtSecret: process.env.JWT_SECRET || 'CHANGE_ME_JWT',
  jwtHours: Number(process.env.JWT_EXPIRY_HOURS || 12),
  business: process.env.BUSINESS_NAME || 'Shopno Hotspot',
  bkash: process.env.BKASH_NUMBER || '',
  nagad: process.env.NAGAD_NUMBER || '',
  tgToken: process.env.TELEGRAM_BOT_TOKEN || '',
  tgChat: process.env.TELEGRAM_CHAT_ID || '',
  maxDevices: Number(process.env.MAX_DEVICES_PER_VOUCHER || 1),
};
let db = load();
// FASKEY resolution: env first, then paired key stored in db.json.
function getFaskey() {
  return CFG.faskey || (db.settings && db.settings.faskey) || '';
}
if (CFG.jwtSecret.startsWith('CHANGE_ME')) {
  console.warn('[warn] JWT_SECRET is still the example value — change it in .env.');
}
if (!getFaskey()) console.log('[info] No FASKEY yet — router will auto-pair on install (LAN only).');
function persist() { save(db); }
function isPrivateIp(ip) {
  const s = String(ip || '').replace(/^::ffff:/, '');
  if (s === '127.0.0.1' || s === '::1') return true;
  return /^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)/.test(s);
}
function lanIps() {
  const out = [];
  for (const list of Object.values(os.networkInterfaces())) {
    for (const a of list || []) if (a.family === 'IPv4' && !a.internal) out.push(a.address);
  }
  return out;
}
function notify(text) { telegram.send(CFG.tgToken, CFG.tgChat, text).catch(() => {}); }

// ---- JWT (HMAC-SHA256, no lib) ----
const b64url = (s) => Buffer.from(s).toString('base64url');
function signJwt(payload) {
  const h = b64url(JSON.stringify({ alg: 'HS256', typ: 'JWT' }));
  const p = b64url(JSON.stringify({ ...payload, exp: Math.floor(Date.now() / 1000) + CFG.jwtHours * 3600 }));
  const sig = crypto.createHmac('sha256', CFG.jwtSecret).update(h + '.' + p).digest('base64url');
  return `${h}.${p}.${sig}`;
}
function verifyJwt(token) {
  try {
    const [h, p, sig] = String(token || '').split('.');
    if (!h || !p || !sig) return null;
    const expect = crypto.createHmac('sha256', CFG.jwtSecret).update(h + '.' + p).digest('base64url');
    if (!crypto.timingSafeEqual(Buffer.from(sig), Buffer.from(expect))) return null;
    const payload = JSON.parse(Buffer.from(p, 'base64url').toString('utf8'));
    if (payload.exp && payload.exp < Date.now() / 1000) return null;
    return payload;
  } catch { return null; }
}
function adminAuth(req) {
  const h = req.headers.authorization || '';
  const token = h.startsWith('Bearer ') ? h.slice(7) : null;
  return token ? verifyJwt(token) : null;
}

// ---- tiny HTTP helpers ----
function sendJson(res, code, obj) {
  const body = JSON.stringify(obj);
  res.writeHead(code, { 'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(body) });
  res.end(body);
}
function sendFile(res, file, type) {
  fs.readFile(file, (err, data) => {
    if (err) { res.writeHead(404); res.end('not found'); return; }
    res.writeHead(200, { 'Content-Type': type, 'Content-Length': data.length });
    res.end(data);
  });
}
function readBody(req) {
  return new Promise((resolve) => {
    let b = '';
    req.on('data', (c) => { b += c; if (b.length > 1e6) req.destroy(); });
    req.on('end', () => {
      try { resolve(b ? JSON.parse(b) : {}); } catch { resolve({}); }
    });
  });
}
// Simple rate limit for voucher tries: 20 attempts / IP / 10 min.
const attempts = new Map();
function rateLimited(ip) {
  const now = Date.now(), win = 10 * 60 * 1000;
  const list = (attempts.get(ip) || []).filter((t) => now - t < win);
  list.push(now);
  attempts.set(ip, list);
  return list.length > 20;
}

// ---- OpenNDS FAS: voucher → auth URL ----
async function handlePortalAuth(req, res) {
  const body = await readBody(req);
  const fasParam = body.fas || new URL(req.url, 'http://x').searchParams.get('fas');
  const code = body.voucher || body.code || '';
  const ip = (req.headers['x-forwarded-for'] || req.socket.remoteAddress || '').toString().split(',')[0].trim();
  if (rateLimited(ip)) return sendJson(res, 429, { ok: false, reason: 'too_many_attempts' });
  const fas = decodeFas(fasParam);
  if (!fas) return sendJson(res, 400, { ok: false, reason: 'bad_fas',
    hint: 'This page only works when OpenNDS redirects you here. Connect to the hotspot Wi-Fi first.' });
  const faskey = getFaskey();
  if (!faskey) return sendJson(res, 503, { ok: false, reason: 'not_paired',
    hint: 'Router not paired yet — run sh install.sh on the router first.' });
  const routerId = body.routerId || fas.gatewayname || 'hx21';
  const check = validate(code, fas.clientmac, db, CFG.maxDevices);
  if (!check.ok) { persist(); return sendJson(res, 200, { ok: false, reason: check.reason }); }
  const v = redeem(check.voucher, fas.clientmac, fas.clientip, routerId);
  persist();
  // Session record (for live monitoring + bandwidth)
  db.sessions.push({ id: crypto.randomUUID(), voucherCode: v.code, mac: fas.clientmac,
    ip: fas.clientip, routerId, startedAt: new Date().toISOString(), endedAt: null,
    downBytes: 0, upBytes: 0, status: 'active' });
  persist();
  const tok = makeTok(fas.hid, faskey);
  const authUrl = buildAuthUrl(fas, tok, {
    sessionlength: v.durationSec,
    uploadrate: v.upKbps,
    downloadrate: v.downKbps,
    uploadquota: v.dataMB ? v.dataMB * 1024 : 0,   // kB
    downloadquota: v.dataMB ? v.dataMB * 1024 : 0,
  });
  notify(`✅ Voucher used: <b>${v.code}</b> (${v.planLabel}) — ${fas.clientmac} via ${routerId}`);
  sendJson(res, 200, { ok: true, authUrl, code: v.code, plan: v.planLabel,
    expiresAt: v.expiresAt, downKbps: v.downKbps });
}

// ---- Router heartbeat (agent.sh, every 60s) ----
async function handleHeartbeat(req, res) {
  const body = await readBody(req);
  const routerId = String(body.routerId || 'hx21');
  const now = new Date().toISOString();
  let r = db.routers.find((x) => x.id === routerId);
  if (!r) {
    r = { id: routerId, name: body.name || routerId, faskey: '', lastSeen: now,
      online: true, clients: 0, downBytes: 0, upBytes: 0, pendingCommand: null };
    db.routers.push(r);
  }
  r.lastSeen = now; r.online = true;
  r.clients = Number(body.clients || 0);
  r.uptime = body.uptime || '';
  r.version = body.version || '';
  // Update per-session bandwidth from ndsctl client list
  if (Array.isArray(body.clientsList)) {
    for (const c of body.clientsList) {
      const s = [...db.sessions].reverse().find((x) => x.mac === c.mac && x.status === 'active');
      if (s) { s.downBytes = Number(c.downloaded || 0); s.upBytes = Number(c.uploaded || 0); }
      const v = db.vouchers.find((x) => x.mac === c.mac && x.status === 'active');
      if (v) { v.downBytes = Number(c.downloaded || 0); v.upBytes = Number(c.uploaded || 0); }
    }
  }
  const cmd = r.pendingCommand; r.pendingCommand = null;
  persist();
  sendJson(res, 200, { ok: true, command: cmd || null, serverTime: now });
}

// ---- Admin API ----
function needAdmin(req, res) {
  const u = adminAuth(req);
  if (!u) { sendJson(res, 401, { ok: false, error: 'unauthorized' }); return null; }
  return u;
}
async function handleAdmin(req, res, url) {
  const p = url.pathname;
  if (p === '/api/admin/login' && req.method === 'POST') {
    const b = await readBody(req);
    if (b.user === CFG.adminUser && b.pass === CFG.adminPass) {
      return sendJson(res, 200, { ok: true, token: signJwt({ user: CFG.adminUser, role: 'admin' }) });
    }
    return sendJson(res, 401, { ok: false, error: 'wrong login' });
  }
  if (!needAdmin(req, res)) return;
  if (p === '/api/admin/stats' && req.method === 'GET') {
    const now = Date.now();
    const active = db.vouchers.filter((v) => v.status === 'active').length;
    const today = db.payments.filter((x) => x.status === 'approved' &&
      new Date(x.createdAt).toDateString() === new Date().toDateString());
    return sendJson(res, 200, { ok: true, business: CFG.business,
      vouchersTotal: db.vouchers.length, vouchersActive: active,
      vouchersUnused: db.vouchers.filter((v) => v.status === 'unused').length,
      routersOnline: db.routers.filter((r) => r.online && now - new Date(r.lastSeen).getTime() < 180000).length,
      routersTotal: db.routers.length,
      earningsToday: today.reduce((s, x) => s + Number(x.amount || 0), 0),
      earningsTotal: db.payments.filter((x) => x.status === 'approved').reduce((s, x) => s + Number(x.amount || 0), 0),
      plans: PLANS, bkash: CFG.bkash, nagad: CFG.nagad });
  }
  if (p === '/api/admin/vouchers' && req.method === 'GET') {
    return sendJson(res, 200, { ok: true, vouchers: [...db.vouchers].reverse().slice(0, 500) });
  }
  if (p === '/api/admin/vouchers/generate' && req.method === 'POST') {
    const b = await readBody(req);
    const plan = String(b.plan || '1d-10mbps');
    const qty = Math.max(1, Math.min(200, Number(b.qty || 1)));
    if (!PLANS[plan]) return sendJson(res, 400, { ok: false, error: 'unknown plan' });
    const made = [];
    for (let i = 0; i < qty; i++) made.push(makeVoucher(plan, db));
    persist();
    return sendJson(res, 200, { ok: true, vouchers: made });
  }
  if (p.startsWith('/api/admin/vouchers/') && p.endsWith('/disable') && req.method === 'POST') {
    const code = decodeURIComponent(p.split('/')[4] || '');
    const v = db.vouchers.find((x) => x.code === code);
    if (!v) return sendJson(res, 404, { ok: false, error: 'not found' });
    v.status = 'expired'; persist();
    return sendJson(res, 200, { ok: true });
  }
  if (p === '/api/admin/live' && req.method === 'GET') {
    const live = db.sessions.filter((s) => s.status === 'active').map((s) => ({
      ...s, voucher: db.vouchers.find((v) => v.code === s.voucherCode) || null }));
    return sendJson(res, 200, { ok: true, sessions: live, routers: db.routers });
  }
  if (p === '/api/admin/routers' && req.method === 'GET') {
    return sendJson(res, 200, { ok: true, routers: db.routers });
  }
  if (/^\/api\/admin\/routers\/[^/]+\/(reboot|backup)$/.test(p) && req.method === 'POST') {
    const id = decodeURIComponent(p.split('/')[4]);
    const action = p.split('/')[5];
    const r = db.routers.find((x) => x.id === id);
    if (!r) return sendJson(res, 404, { ok: false, error: 'router not found' });
    r.pendingCommand = action; persist();
    return sendJson(res, 200, { ok: true, queued: action, note: 'Router picks it up on its next heartbeat (within 60s).' });
  }
  if (p === '/api/admin/payments' && req.method === 'GET') {
    return sendJson(res, 200, { ok: true, payments: [...db.payments].reverse().slice(0, 500) });
  }
  if (/^\/api\/admin\/payments\/[^/]+\/(approve|reject)$/.test(p) && req.method === 'POST') {
    const id = p.split('/')[4], action = p.split('/')[5];
    const pay = db.payments.find((x) => x.id === id);
    if (!pay) return sendJson(res, 404, { ok: false, error: 'not found' });
    if (action === 'approve' && pay.status === 'pending') {
      pay.status = 'approved';
      const v = makeVoucher(pay.plan, db);
      pay.voucherCode = v.code;
      db.earnings.push({ id: crypto.randomUUID(), amount: pay.amount, method: pay.method, at: new Date().toISOString() });
      persist();
      notify(`💰 Payment approved: ৳${pay.amount} (${pay.method}, Trx ${pay.trxid}) — voucher <b>${v.code}</b>`);
      return sendJson(res, 200, { ok: true, voucherCode: v.code });
    }
    pay.status = 'rejected'; persist();
    return sendJson(res, 200, { ok: true });
  }
  return sendJson(res, 404, { ok: false, error: 'unknown admin route' });
}

// ---- Public payment order (portal "Buy voucher") ----
async function handlePaymentOrder(req, res) {
  const b = await readBody(req);
  const method = String(b.method || '').toLowerCase();
  if (!['bkash', 'nagad', 'cash'].includes(method)) return sendJson(res, 400, { ok: false, error: 'bad method' });
  if (!PLANS[b.plan]) return sendJson(res, 400, { ok: false, error: 'bad plan' });
  if (!b.trxid || String(b.trxid).trim().length < 6) return sendJson(res, 400, { ok: false, error: 'TrxID required' });
  const pay = { id: crypto.randomUUID(), method, trxid: String(b.trxid).trim().toUpperCase(),
    amount: PLANS[b.plan].price, plan: b.plan, phone: String(b.phone || ''),
    status: 'pending', voucherCode: null, createdAt: new Date().toISOString() };
  db.payments.push(pay); persist();
  notify(`💳 New payment: ৳${pay.amount} via ${method} — Trx <b>${pay.trxid}</b> — approve in Admin → Earnings.`);
  sendJson(res, 200, { ok: true, id: pay.id, note: 'Pending verification. Your voucher will be issued after approval.' });
}

// ---- Static files ----
const PUBLIC = path.join(__dirname, 'public');
const MIME = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript', '.css': 'text/css', '.png': 'image/png', '.jpg': 'image/jpeg' };
function serveStatic(req, res, url) {
  let fp = url.pathname;
  if (fp === '/' || fp === '') fp = '/portal/index.html';
  if (fp === '/admin' || fp === '/admin/') fp = '/admin/index.html';
  if (fp === '/portal' || fp === '/portal/') fp = '/portal/index.html';
  const file = path.normalize(path.join(PUBLIC, fp));
  if (!file.startsWith(PUBLIC)) { res.writeHead(403); return res.end('forbidden'); }
  sendFile(res, file, MIME[path.extname(file)] || 'application/octet-stream');
}

// ---- Router: mark offline routers every minute ----
setInterval(() => {
  const now = Date.now(); let changed = false;
  for (const r of db.routers) {
    const was = r.online;
    r.online = now - new Date(r.lastSeen).getTime() < 180000;
    if (was && !r.online) { changed = true; notify(`⚠️ Router offline: <b>${r.id}</b> (no heartbeat for 3 min)`); }
  }
  if (changed) persist();
}, 60000);

// ---- Main server ----
const server = http.createServer(async (req, res) => {
  try {
    const url = new URL(req.url, 'http://x');
    // CORS for the portal (phones hit it from the hotspot network)
    res.setHeader('Access-Control-Allow-Origin', '*');
    res.setHeader('Access-Control-Allow-Headers', 'Content-Type, Authorization');
    if (req.method === 'OPTIONS') { res.writeHead(204); return res.end(); }
    if (url.pathname === '/health') return sendJson(res, 200, { ok: true, business: CFG.business, time: new Date().toISOString(), paired: !!getFaskey(), lan: lanIps() });
    if (url.pathname === '/api/setup/status') return sendJson(res, 200, { ok: true, paired: !!getFaskey(), lan: lanIps(), port: CFG.port });
    if (url.pathname === '/api/setup/pair' && req.method === 'POST') {
      // Auto-pair: router generates a FASKEY on install and shares it here.
      // LAN only (private IP). First pairing wins; later ones get 409.
      const peer = (req.headers['x-forwarded-for'] || req.socket.remoteAddress || '').toString().split(',')[0].trim();
      if (!isPrivateIp(peer)) return sendJson(res, 403, { ok: false, error: 'pairing is LAN-only' });
      const b = await readBody(req);
      if (!b.faskey || String(b.faskey).length < 16) return sendJson(res, 400, { ok: false, error: 'bad faskey' });
      if (CFG.faskey) return sendJson(res, 200, { ok: true, paired: true, via: 'env' });
      const existing = db.settings && db.settings.faskey;
      if (existing && existing !== b.faskey) return sendJson(res, 409, { ok: false, error: 'already_paired', hint: 'Delete backend/data/db.json to re-pair.' });
      db.settings = db.settings || {}; db.settings.faskey = String(b.faskey); db.settings.pairedRouter = String(b.routerId || 'hx21'); db.settings.pairedAt = new Date().toISOString();
      persist();
      console.log(`[pair] Router ${b.routerId || 'hx21'} paired from ${peer}`);
      return sendJson(res, 200, { ok: true, paired: true });
    }
    if (url.pathname === '/api/config') return sendJson(res, 200, { ok: true, business: CFG.business, plans: PLANS, bkash: CFG.bkash, nagad: CFG.nagad });
    if (url.pathname === '/portal/auth' && (req.method === 'POST' || req.method === 'GET')) return handlePortalAuth(req, res);
    if (url.pathname === '/api/router/heartbeat' && req.method === 'POST') return handleHeartbeat(req, res);
    if (url.pathname === '/api/payments/order' && req.method === 'POST') return handlePaymentOrder(req, res);
    if (url.pathname === '/api/payments/callback' && req.method === 'POST') {
      // Placeholder for a future bKash PGW / Nagad merchant callback.
      // Wire the gateway's verify + capture here, then approve the matching payment.
      return sendJson(res, 501, { ok: false, error: 'merchant callback not configured — use manual TrxID approval in Admin' });
    }
    if (url.pathname.startsWith('/api/admin/')) return handleAdmin(req, res, url);
    return serveStatic(req, res, url);
  } catch (e) {
    console.error(e);
    sendJson(res, 500, { ok: false, error: 'server error' });
  }
});
server.listen(CFG.port, () => {
  console.log(`HX21 Hotspot backend (LOCAL) running on :${CFG.port}`);
  for (const ip of lanIps()) {
    console.log(`  Portal:  http://${ip}:${CFG.port}/portal/`);
    console.log(`  Admin:   http://${ip}:${CFG.port}/admin/`);
  }
  console.log(`  Local:   http://localhost:${CFG.port}/admin/`);
  console.log(`  FAS:     Level 1, faskey ${getFaskey() ? 'set' : 'NOT SET — router will auto-pair on install'}`);
  console.log(`  NOTE:    192.168.1.1 is the ROUTER, not this backend. Use a LAN IP above.`);
});
