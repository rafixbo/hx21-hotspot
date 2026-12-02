// OpenNDS FAS Level 1 — decode + auth.
// Docs: https://opennds.readthedocs.io/en/stable/fas.html
// Level 1: NDS sends ?fas=<base64> where the decoded string is a
// comma-space separated list: "hid=..., clientip=..., clientmac=...,
// gatewayname=..., gatewayaddress=..., authdir=..., originurl=...,
// clientif=..., ..."
//   hid  = sha256(client_token) — the raw token is NEVER sent.
//   FAS must return tok = sha256(hid + faskey)  (hex, lowercase)
//   and redirect the client to:
//     http://<gatewayaddress>:2050/opennds_auth/?tok=<tok>
//       &redir=<originurl>&sessionlength=<sec>&uploadrate=<kbit/s>
//       &downloadrate=<kbit/s>&uploadquota=<kB>&downloadquota=<kB>
// OpenNDS verifies tok itself. If it does not match, auth fails.
'use strict';
const crypto = require('crypto');

function sha256hex(s) {
  return crypto.createHash('sha256').update(String(s), 'utf8').digest('hex');
}

// Decode the `fas` query param into an object.
// Returns null on bad base64 / bad format.
function decodeFas(fasParam) {
  if (!fasParam) return null;
  let decoded;
  try {
    decoded = Buffer.from(String(fasParam), 'base64').toString('utf8');
  } catch { return null; }
  // Some clients URL-encode the base64 (+ becomes space). Repair it.
  if (!decoded.includes('hid=') && fasParam.includes(' ')) {
    try {
      decoded = Buffer.from(String(fasParam).replace(/ /g, '+'), 'base64').toString('utf8');
    } catch { return null; }
  }
  const out = {};
  for (const part of decoded.split(', ')) {
    const i = part.indexOf('=');
    if (i <= 0) continue;
    out[part.slice(0, i).trim()] = part.slice(i + 1).trim();
  }
  if (!out.hid || !out.clientmac || !out.gatewayaddress) return null;
  // gatewayaddress may be "192.168.10.1" — keep as-is.
  // originurl is the URL the user originally wanted.
  out.redir = out.originurl || out.redir || 'http://example.com/';
  return out;
}

// tok to hand back to OpenNDS.
function makeTok(hid, faskey) {
  return sha256hex(hid + faskey);
}

// Build the OpenNDS auth redirect URL.
// opts: sessionlength (seconds), uploadrate/downloadrate (kbit/s),
//       uploadquota/downloadquota (kilobytes, 0 = unlimited)
function buildAuthUrl(fas, tok, opts = {}) {
  const gw = fas.gatewayaddress;
  const port = 2050; // OpenNDS gateway port (default)
  const q = new URLSearchParams();
  q.set('tok', tok);
  q.set('redir', fas.redir);
  if (opts.sessionlength) q.set('sessionlength', String(opts.sessionlength));
  if (opts.uploadrate) q.set('uploadrate', String(opts.uploadrate));
  if (opts.downloadrate) q.set('downloadrate', String(opts.downloadrate));
  if (opts.uploadquota) q.set('uploadquota', String(opts.uploadquota));
  if (opts.downloadquota) q.set('downloadquota', String(opts.downloadquota));
  return `http://${gw}:${port}/opennds_auth/?${q.toString()}`;
}

module.exports = { sha256hex, decodeFas, makeTok, buildAuthUrl };
