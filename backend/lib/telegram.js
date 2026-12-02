// Telegram alerts — optional. No token configured = silent no-op.
// Uses only Node's built-in https, no npm deps.
'use strict';
const https = require('https');

function send(token, chatId, text) {
  if (!token || !chatId || !text) return Promise.resolve(false);
  const body = JSON.stringify({ chat_id: chatId, text, parse_mode: 'HTML' });
  return new Promise((resolve) => {
    const req = https.request(
      { hostname: 'api.telegram.org', path: `/bot${token}/sendMessage`, method: 'POST',
        headers: { 'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(body) } },
      (res) => { res.resume(); res.on('end', () => resolve(res.statusCode === 200)); }
    );
    req.on('error', () => resolve(false));
    req.setTimeout(5000, () => { req.destroy(); resolve(false); });
    req.end(body);
  });
}

module.exports = { send };
