// Tiny JSON-file store — no database server, no npm deps.
// Atomic: write to tmp file then rename. Good enough for a voucher
// business (hundreds of vouchers, not millions). If you outgrow it,
// swap this file for SQLite — the rest of the code only uses
// db.read() / db.write() / db.collection helpers below.
'use strict';
const fs = require('fs');
const path = require('path');

const DATA_DIR = path.join(__dirname, '..', 'data');
const DB_FILE = path.join(DATA_DIR, 'db.json');

function emptyDb() {
  return {
    version: 1,
    createdAt: new Date().toISOString(),
    routers: [],      // {id, name, faskey, lastSeen, online, clients, downBytes, upBytes}
    vouchers: [],     // {code, plan, price, downKbps, upKbps, durationSec, dataMB,
                      //  status: unused|active|expired|used, createdAt, firstUsedAt,
                      //  expiresAt, mac, routerId, usedByIp, downBytes, upBytes}
    sessions: [],     // {id, voucherCode, mac, ip, routerId, startedAt, endedAt,
                      //  downBytes, upBytes, status}
    payments: [],     // {id, method: bkash|nagad|cash, trxid, amount, plan,
                      //  phone, status: pending|approved|rejected, voucherCode, createdAt}
    earnings: [],     // derived from approved payments, kept as a log too
    settings: { businessName: 'Shopno Hotspot', currency: 'BDT' },
  };
}

function load() {
  fs.mkdirSync(DATA_DIR, { recursive: true });
  if (!fs.existsSync(DB_FILE)) {
    const db = emptyDb();
    save(db);
    return db;
  }
  try {
    return JSON.parse(fs.readFileSync(DB_FILE, 'utf8'));
  } catch {
    // Corrupt file — keep a backup, start fresh rather than crash.
    fs.copyFileSync(DB_FILE, DB_FILE + '.corrupt-' + Date.now());
    const db = emptyDb();
    save(db);
    return db;
  }
}

function save(db) {
  fs.mkdirSync(DATA_DIR, { recursive: true });
  const tmp = DB_FILE + '.tmp';
  fs.writeFileSync(tmp, JSON.stringify(db, null, 2));
  fs.renameSync(tmp, DB_FILE);
}

module.exports = { load, save, emptyDb, DB_FILE };
