// hotspotd — HX21 Hotspot in Go. One static binary, no runtime, no Node/PHP.
// Serves two listeners:
//
//	FAS portal : hotspot IP:9090  (OpenNDS FAS Level 1, reachable from hotspot clients)
//	Admin      : LAN IP:<free port> (LAN only, admin / password in /etc/hotspot/admin.pass)
//
// Storage is the SAME format as the shell version, so vouchers survive a
// switch shell <-> Go: /etc/hotspot/vouchers.txt
//
//	CODE,DOWN_KBPS,UP_KBPS,DATA_MB,DURATION_SEC,FIRST_USED_EPOCH
//
// FAS Level 1 (OpenNDS docs): NDS sends ?fas=<base64 "hid=..., clientip=...,
// clientmac=..., gatewayaddress=..., originurl=...">. FAS must return
// tok = sha256(hid + faskey) and redirect to
// http://<gatewayaddress>:2050/opennds_auth/?tok=...&redir=...
//
//	&sessionlength=...&uploadrate=...&downloadrate=...
package main

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"flag"
	"fmt"
	"html"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

type Plan struct {
	Label string
	Price int
	Down  int // kbit/s
	Up    int // kbit/s
	Data  int // MB, 0 = unlimited
	Dur   int // seconds
}

var plans = map[string]Plan{
	"1h-5mbps":     {"1 Hour — 5 Mbps", 10, 5120, 2048, 0, 3600},
	"6h-5mbps":     {"6 Hours — 5 Mbps", 20, 5120, 2048, 0, 21600},
	"1d-10mbps":    {"1 Day — 10 Mbps", 30, 10240, 5120, 0, 86400},
	"7d-10mbps":    {"7 Days — 10 Mbps", 100, 10240, 5120, 0, 604800},
	"30d-10mbps":   {"30 Days — 10 Mbps", 300, 10240, 5120, 0, 2592000},
	"1d-5mbps-2gb": {"1 Day — 5 Mbps — 2GB", 25, 5120, 2048, 2048, 86400},
}

func planGet(id string) Plan {
	if p, ok := plans[id]; ok {
		return p
	}
	return plans["1d-10mbps"]
}

type Voucher struct {
	Code  string
	Down  int
	Up    int
	Data  int
	Dur   int
	First int64 // epoch, 0 = never used
}

type Store struct {
	dir      string
	master   string
	live     string
	payments string
	earnings string
	phoneMap string
	passFile string
	bkash    string
	nagad    string
	fasKey   string
	sessDir  string
	macBind  string // CODE,MAC — voucher locked to 1st device (strict MAC)
	macBlock string // one blocked MAC per line
	sessions string // login log: time,code,mac,ip,result
	mu       sync.Mutex
}

// STRICT rules (see validate):
//   TIME: voucher time is wall-clock from FIRST use. Every login re-checks
//     remaining = duration - (now - firstUsed). 0 or less = expired, no login.
//     OpenNDS also gets sessionlength=remaining, so it kicks the user at expiry.
//   MAC: 1 voucher = 1 device. The first MAC that uses a code is bound to it.
//     Any other MAC with the same code is rejected. A blocked MAC is rejected
//     for every code. Admin can unbind / unblock from /admin/macs.

func NewStore(dir string) *Store {
	s := &Store{
		dir:      dir,
		master:   filepath.Join(dir, "vouchers.txt"),
		live:     "/tmp/ndslog/vouchers.txt",
		payments: filepath.Join(dir, "payments.txt"),
		earnings: filepath.Join(dir, "earnings.txt"),
		phoneMap: filepath.Join(dir, "phone-vouchers.txt"),
		passFile: filepath.Join(dir, "admin.pass"),
		bkash:    filepath.Join(dir, "bkash.txt"),
		nagad:    filepath.Join(dir, "nagad.txt"),
		sessDir:  "/tmp/hotspot-sessions",
		macBind:  filepath.Join(dir, "voucher-macs.txt"),
		macBlock: filepath.Join(dir, "mac-block.txt"),
		sessions: filepath.Join(dir, "sessions.txt"),
	}
	_ = os.MkdirAll(dir, 0755)
	_ = os.MkdirAll("/tmp/ndslog", 0755)
	_ = os.MkdirAll(s.sessDir, 0755)
	for _, f := range []string{s.master, s.payments, s.earnings, s.phoneMap, s.macBind, s.macBlock, s.sessions} {
		if _, err := os.Stat(f); os.IsNotExist(err) {
			_ = os.WriteFile(f, nil, 0644)
		}
	}
	if _, err := os.Stat(s.passFile); os.IsNotExist(err) {
		_ = os.WriteFile(s.passFile, []byte("admin123"), 0600)
	}
	// FAS key: auto-generate once, persist, reuse on every restart.
	kf := filepath.Join(dir, "faskey")
	if b, err := os.ReadFile(kf); err == nil && len(strings.TrimSpace(string(b))) > 0 {
		s.fasKey = strings.TrimSpace(string(b))
	} else {
		s.fasKey = randomHex(16)
		_ = os.WriteFile(kf, []byte(s.fasKey), 0600)
	}
	return s
}

func randomHex(n int) string {
	b := make([]byte, n)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

const codeAlphabet = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ" // no 0/1/O/I

func genCode() string {
	b := make([]byte, 8)
	_, _ = rand.Read(b)
	var sb strings.Builder
	sb.WriteString("SL-")
	for i, v := range b {
		if i == 4 {
			sb.WriteString("-")
		}
		sb.WriteByte(codeAlphabet[int(v)%len(codeAlphabet)])
	}
	return sb.String()
}

func (s *Store) loadVouchers() []Voucher {
	b, err := os.ReadFile(s.master)
	if err != nil {
		return nil
	}
	var out []Voucher
	for _, line := range strings.Split(string(b), "\n") {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		f := strings.Split(line, ",")
		if len(f) < 6 {
			continue
		}
		v := Voucher{Code: f[0]}
		v.Down, _ = strconv.Atoi(f[1])
		v.Up, _ = strconv.Atoi(f[2])
		v.Data, _ = strconv.Atoi(f[3])
		v.Dur, _ = strconv.Atoi(f[4])
		v.First, _ = strconv.ParseInt(f[5], 10, 64)
		out = append(out, v)
	}
	return out
}

func (s *Store) saveVouchers(vs []Voucher) {
	var sb strings.Builder
	for _, v := range vs {
		fmt.Fprintf(&sb, "%s,%d,%d,%d,%d,%d\n", v.Code, v.Down, v.Up, v.Data, v.Dur, v.First)
	}
	_ = os.WriteFile(s.master, []byte(sb.String()), 0644)
	// Live roll in RAM — OpenNDS / watchdog read it. Ignore errors (no /tmp on test box is fine).
	_ = os.WriteFile(s.live, []byte(sb.String()), 0644)
}

func (s *Store) addVoucher(planID, phone string) string {
	s.mu.Lock()
	defer s.mu.Unlock()
	p := planGet(planID)
	vs := s.loadVouchers()
	exists := func(c string) bool {
		for _, v := range vs {
			if v.Code == c {
				return true
			}
		}
		return false
	}
	code := ""
	for i := 0; i < 20; i++ {
		code = genCode()
		if !exists(code) {
			break
		}
	}
	vs = append(vs, Voucher{Code: code, Down: p.Down, Up: p.Up, Data: p.Data, Dur: p.Dur, First: 0})
	s.saveVouchers(vs)
	if phone != "" {
		f, _ := os.OpenFile(s.phoneMap, os.O_APPEND|os.O_WRONLY|os.O_CREATE, 0644)
		if f != nil {
			fmt.Fprintf(f, "%s,%s\n", phone, code)
			_ = f.Close()
		}
	}
	return code
}

func (s *Store) isBlockedMAC(mac string) bool {
	mac = strings.ToLower(strings.TrimSpace(mac))
	if mac == "" {
		return false
	}
	if b, err := os.ReadFile(s.macBlock); err == nil {
		for _, line := range strings.Split(string(b), "\n") {
			if strings.ToLower(strings.TrimSpace(line)) == mac {
				return true
			}
		}
	}
	return false
}

func (s *Store) boundMAC(code string) string {
	if b, err := os.ReadFile(s.macBind); err == nil {
		for _, line := range strings.Split(string(b), "\n") {
			f := strings.Split(strings.TrimSpace(line), ",")
			if len(f) == 2 && f[0] == code {
				return strings.ToLower(f[1])
			}
		}
	}
	return ""
}

func (s *Store) bindMAC(code, mac string) {
	mac = strings.ToLower(strings.TrimSpace(mac))
	if mac == "" || s.boundMAC(code) != "" {
		return
	}
	f, err := os.OpenFile(s.macBind, os.O_APPEND|os.O_WRONLY|os.O_CREATE, 0644)
	if err != nil {
		return
	}
	defer f.Close()
	fmt.Fprintf(f, "%s,%s\n", code, mac)
}

func (s *Store) logSession(code, mac, ip, result string) {
	s.appendLine(s.sessions, fmt.Sprintf("%s,%s,%s,%s,%s", time.Now().Format("2006-01-02 15:04:05"), code, strings.ToLower(mac), ip, result))
}

// validate — STRICT time + MAC. Punches first-use and returns
// (voucher, remainingSec, ok, reason).
func (s *Store) validate(code, mac, ip string) (Voucher, int, bool, string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	mac = strings.ToLower(strings.TrimSpace(mac))
	// MAC rule 1: blocked MAC — rejected for every code.
	if s.isBlockedMAC(mac) {
		s.logSession(code, mac, ip, "blocked-mac")
		return Voucher{}, 0, false, "This device is blocked."
	}
	vs := s.loadVouchers()
	now := time.Now().Unix()
	for i, v := range vs {
		if v.Code != code {
			continue
		}
		// TIME rule: remaining is re-checked on EVERY login.
		if v.First != 0 {
			remain := int(v.Dur) - int(now-v.First)
			if remain <= 0 {
				s.logSession(code, mac, ip, "expired")
				return v, 0, false, "Voucher expired."
			}
			// MAC rule 2: 1 voucher = 1 device.
			if bound := s.boundMAC(code); bound != "" && mac != "" && bound != mac {
				s.logSession(code, mac, ip, "mac-mismatch")
				return v, 0, false, "This voucher is already used on another device."
			}
			s.logSession(code, mac, ip, "ok")
			return v, remain, true, ""
		}
		// First use: punch time AND bind MAC.
		vs[i].First = now
		s.saveVouchers(vs)
		s.bindMAC(code, mac)
		s.logSession(code, mac, ip, "ok-first-use")
		return vs[i], v.Dur, true, ""
	}
	s.logSession(code, mac, ip, "not-found")
	return Voucher{}, 0, false, "Voucher not found."
}

func (s *Store) disable(code string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	var kept []Voucher
	for _, v := range s.loadVouchers() {
		if v.Code != code {
			kept = append(kept, v)
		}
	}
	s.saveVouchers(kept)
}

func (s *Store) readFile(p, def string) string {
	b, err := os.ReadFile(p)
	if err != nil {
		return def
	}
	return strings.TrimSpace(string(b))
}

func (s *Store) appendLine(p, line string) {
	f, err := os.OpenFile(p, os.O_APPEND|os.O_WRONLY|os.O_CREATE, 0644)
	if err != nil {
		return
	}
	defer f.Close()
	fmt.Fprintln(f, line)
}

// --- FAS Level 1 ---
type FAS struct {
	Hid, ClientIP, ClientMAC, GatewayName, GatewayAddr, Redir string
}

func decodeFAS(param string) *FAS {
	if param == "" {
		return nil
	}
	dec := func(p string) (string, bool) {
		b, err := base64.StdEncoding.DecodeString(p)
		if err != nil {
			return "", false
		}
		return string(b), true
	}
	raw, ok := dec(param)
	if !ok || !strings.Contains(raw, "hid=") {
		raw, ok = dec(strings.ReplaceAll(param, " ", "+"))
		if !ok {
			return nil
		}
	}
	f := &FAS{}
	for _, part := range strings.Split(raw, ", ") {
		kv := strings.SplitN(part, "=", 2)
		if len(kv) != 2 {
			continue
		}
		k, v := strings.TrimSpace(kv[0]), strings.TrimSpace(kv[1])
		switch k {
		case "hid":
			f.Hid = v
		case "clientip":
			f.ClientIP = v
		case "clientmac":
			f.ClientMAC = v
		case "gatewayname":
			f.GatewayName = v
		case "gatewayaddress":
			f.GatewayAddr = v
		case "originurl":
			f.Redir = v
		case "redir":
			if f.Redir == "" {
				f.Redir = v
			}
		}
	}
	if f.Hid == "" || f.ClientMAC == "" || f.GatewayAddr == "" {
		return nil
	}
	if f.Redir == "" {
		f.Redir = "http://example.com/"
	}
	return f
}

func makeTok(hid, faskey string) string {
	h := sha256.Sum256([]byte(hid + faskey))
	return hex.EncodeToString(h[:])
}

func buildAuthURL(f *FAS, tok string, v Voucher, remain int) string {
	q := "tok=" + tok + "&redir=" + urlQueryEscape(f.Redir)
	q += "&sessionlength=" + strconv.Itoa(remain)
	q += "&uploadrate=" + strconv.Itoa(v.Up)
	q += "&downloadrate=" + strconv.Itoa(v.Down)
	if v.Data > 0 {
		q += "&downloadquota=" + strconv.Itoa(v.Data*1024)
	}
	return "http://" + f.GatewayAddr + ":2050/opennds_auth/?" + q
}

func urlQueryEscape(s string) string {
	// net/url escaping without importing url in this chunk (used by handlers too)
	r := strings.NewReplacer("%", "%25", "&", "%26", "=", "%3D", " ", "%20", "+", "%2B", "?", "%3F", "#", "%23")
	return r.Replace(s)
}

// --- free port (same rule as shell: never 80/443/2050/53/67/68) ---
func portFree(port int) bool {
	ln, err := net.Listen("tcp", ":"+strconv.Itoa(port))
	if err != nil {
		return false
	}
	_ = ln.Close()
	return true
}

func findFreePort(pref int) int {
	if portFree(pref) {
		return pref
	}
	for _, c := range []int{8080, 8081, 8082, 8888, 8000, 9000, 8443, 18080, 18081, 18082} {
		if c != pref && portFree(c) {
			return c
		}
	}
	for p := 8100; p <= 8199; p++ {
		if portFree(p) {
			return p
		}
	}
	return 8080
}

func esc(s string) string { return html.EscapeString(s) }

var _ = sort.Strings
var _ = exec.Command

// --- Portal (FAS) ---
const portalCSS = `<style>*{box-sizing:border-box}body{font-family:system-ui,sans-serif;margin:0;background:#fdf2f4;color:#222}.box{max-width:420px;margin:40px auto;background:#fff;padding:28px;border-radius:20px;box-shadow:0 8px 30px rgba(217,52,94,.15)}h1{color:#D9345E;font-size:22px}input,select{width:100%;padding:13px;margin:8px 0;border:2px solid #f0d0d6;border-radius:12px;font-size:16px}button{width:100%;padding:13px;background:#D9345E;color:#fff;border:0;border-radius:12px;font-size:17px;font-weight:700;cursor:pointer}.plan{display:flex;justify-content:space-between;padding:10px;border-bottom:1px solid #f0e0e3}.err{color:#c00;background:#ffe8e8;padding:10px;border-radius:10px}.ok{color:#0a6b0a;background:#d4f5d4;padding:10px;border-radius:10px}small{color:#888}</style>`

func portalPage(f *FAS, msg, msgClass string) string {
	fas := ""
	if f != nil {
		// Re-encode the original fas string is not available here; the form
		// carries hid/gw/redir instead — handlers rebuild the auth URL from those.
		fas = f.Hid
	}
	_ = fas
	var plansHTML strings.Builder
	ids := []string{"1h-5mbps", "6h-5mbps", "1d-10mbps", "7d-10mbps", "30d-10mbps"}
	for _, id := range ids {
		p := plans[id]
		fmt.Fprintf(&plansHTML, `<div class="plan"><span>%s</span><b>৳%d</b></div>`, esc(p.Label), p.Price)
	}
	msgHTML := ""
	if msg != "" {
		msgHTML = `<p class="` + msgClass + `">` + esc(msg) + `</p>`
	}
	// Hidden fields carry the FAS context through the voucher POST.
	// clientmac is carried too — the strict MAC check needs the real MAC
	// OpenNDS gave us, not a value the user typed.
	hid, gw, redir, cmac := "", "", "", ""
	if f != nil {
		hid, gw, redir, cmac = f.Hid, f.GatewayAddr, f.Redir, f.ClientMAC
	}
	return `<!DOCTYPE html><html lang="bn"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Shopno-Hotspot — Wi-Fi</title>` + portalCSS + `</head><body>
<div class="box"><h1>📶 Shopno-Hotspot</h1><p>Voucher code diye Wi-Fi chalu korun.</p>` + msgHTML + `
<form method="post" action="/fas/login"><input type="hidden" name="hid" value="` + esc(hid) + `"><input type="hidden" name="gw" value="` + esc(gw) + `"><input type="hidden" name="redir" value="` + esc(redir) + `"><input type="hidden" name="clientmac" value="` + esc(cmac) + `">
<input name="code" placeholder="Voucher code — jemon SL-XXXX-XXXX" required><button>Connect Wi-Fi</button></form>
<h3>Buy a voucher — bKash / Nagad</h3>` + plansHTML.String() + `
<form method="post" action="/fas/buy"><select name="plan"><option value="1h-5mbps">1 Hour — ৳10</option><option value="6h-5mbps">6 Hours — ৳20</option><option value="1d-10mbps" selected>1 Day — ৳30</option><option value="7d-10mbps">7 Days — ৳100</option><option value="30d-10mbps">30 Days — ৳300</option></select>
<input name="phone" placeholder="Phone number" required><input name="trx" placeholder="bKash/Nagad TrxID" required><button>Submit Payment</button></form>
<p><small>Payment approve hole voucher code phone e paben.</small></p>
<form method="get" action="/fas/lookup"><input name="phone" placeholder="Phone diye code khujun"><button>Find My Code</button></form>
</div></body></html>`
}

func (s *Store) fasHandler(w http.ResponseWriter, r *http.Request) {
	// OpenNDS redirects here with ?fas=<base64>. Keep it simple: decode, show portal.
	f := decodeFAS(r.URL.Query().Get("fas"))
	if f == nil && r.URL.Query().Get("hid") != "" {
		f = &FAS{Hid: r.URL.Query().Get("hid"), GatewayAddr: r.URL.Query().Get("gw"), Redir: r.URL.Query().Get("redir"), ClientMAC: r.URL.Query().Get("clientmac")}
	}
	if f == nil {
		// Direct visit (no OpenNDS) — show the portal anyway, auth will fail
		// gracefully if there is no hid. Useful for testing.
		f = &FAS{GatewayAddr: "192.168.10.1", Redir: "http://example.com/"}
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	fmt.Fprint(w, portalPage(f, "", ""))
}

func (s *Store) fasLogin(w http.ResponseWriter, r *http.Request) {
	if err := r.ParseForm(); err != nil {
		http.Error(w, "bad form", 400)
		return
	}
	code := strings.ToUpper(strings.TrimSpace(r.Form.Get("code")))
	hid, gw, redir := r.Form.Get("hid"), r.Form.Get("gw"), r.Form.Get("redir")
	cmac := strings.ToLower(strings.TrimSpace(r.Form.Get("clientmac")))
	f := &FAS{Hid: hid, GatewayAddr: gw, Redir: redir, ClientMAC: cmac}
	if hid == "" || gw == "" {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		fmt.Fprint(w, portalPage(f, "No OpenNDS session (hid missing). Join the hotspot Wi-Fi again so the portal opens automatically.", "err"))
		return
	}
	// Strict check: time + MAC, with the client's IP for the session log.
	clientIP := r.RemoteAddr
	if idx := strings.LastIndex(clientIP, ":"); idx > 0 {
		clientIP = clientIP[:idx]
	}
	v, remain, ok, reason := s.validate(code, cmac, clientIP)
	if !ok {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		fmt.Fprint(w, portalPage(f, reason, "err"))
		return
	}
	tok := makeTok(hid, s.fasKey)
	http.Redirect(w, r, buildAuthURL(f, tok, v, remain), http.StatusFound)
}

func (s *Store) fasBuy(w http.ResponseWriter, r *http.Request) {
	if err := r.ParseForm(); err != nil {
		http.Error(w, "bad form", 400)
		return
	}
	trx := strings.ToUpper(strings.TrimSpace(r.Form.Get("trx")))
	plan := r.Form.Get("plan")
	phone := strings.TrimSpace(r.Form.Get("phone"))
	if trx == "" || phone == "" {
		http.Error(w, "TrxID and phone are required", 400)
		return
	}
	s.mu.Lock()
	s.appendLine(s.payments, fmt.Sprintf("%s,%s,%s,,pending,", trx, plan, phone))
	s.mu.Unlock()
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	fmt.Fprint(w, `<!DOCTYPE html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Payment received</title>`+portalCSS+`</head><body><div class="box"><p class="ok">Payment submitted! TrxID `+esc(trx)+` — admin approve korle voucher code paben.</p><p><a href="/fas/">← Back</a></p></div></body></html>`)
}

func (s *Store) fasLookup(w http.ResponseWriter, r *http.Request) {
	phone := strings.TrimSpace(r.URL.Query().Get("phone"))
	code := ""
	if phone != "" {
		if b, err := os.ReadFile(s.phoneMap); err == nil {
			for _, line := range strings.Split(string(b), "\n") {
				f := strings.Split(strings.TrimSpace(line), ",")
				if len(f) == 2 && f[0] == phone {
					code = f[1]
				}
			}
		}
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	msg := "No approved voucher found for this phone yet."
	cls := "err"
	if code != "" {
		msg = "Your voucher code: " + code
		cls = "ok"
	}
	fmt.Fprint(w, `<!DOCTYPE html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Find my code</title>`+portalCSS+`</head><body><div class="box"><p class="`+cls+`">`+esc(msg)+`</p><p><a href="/fas/">← Back</a></p></div></body></html>`)
}

// --- Admin ---
const adminCSS = `<style>*{box-sizing:border-box}body{font-family:system-ui,sans-serif;margin:0;background:#fdf2f4;color:#222}header{background:#D9345E;color:#fff;padding:16px 20px;position:sticky;top:0}.nav{margin-top:8px;display:flex;gap:8px;flex-wrap:wrap}.nav a{color:#fff;text-decoration:none;background:rgba(255,255,255,.18);padding:7px 13px;border-radius:20px;font-size:14px}.nav a.on{background:#fff;color:#D9345E;font-weight:700}main{max-width:980px;margin:0 auto;padding:16px}.cards{display:grid;grid-template-columns:repeat(auto-fit,minmax(160px,1fr));gap:12px;margin:12px 0}.card{background:#fff;border-radius:16px;padding:16px;box-shadow:0 2px 12px rgba(217,52,94,.10);border-top:4px solid #D9345E}.card small{color:#888}.card b{font-size:28px;display:block;color:#D9345E}.box{background:#fff;border-radius:16px;padding:16px;box-shadow:0 2px 12px rgba(0,0,0,.05);margin:12px 0}table{width:100%;border-collapse:collapse}td,th{padding:10px;border-bottom:1px solid #f0e0e3;text-align:left;font-size:14px;word-break:break-all}th{color:#D9345E}input,select{padding:11px;border:2px solid #f0d0d6;border-radius:12px;font-size:15px}button,.btn{padding:11px 16px;background:#D9345E;color:#fff;border:0;border-radius:12px;cursor:pointer;font-size:15px;font-weight:700;text-decoration:none;display:inline-block}button.ghost,.btn.ghost{background:#fff;color:#D9345E;border:2px solid #D9345E}.badge{padding:4px 10px;border-radius:20px;font-size:12px;font-weight:700;background:#eee}.badge.used{background:#ffe8e8;color:#a00}.badge.unused{background:#e3ecff;color:#144}.badge.pending{background:#fff3cd;color:#664}.badge.ok{background:#d4f5d4;color:#0a6b0a}.search{width:100%;margin:10px 0}@media(max-width:600px){.cards{grid-template-columns:1fr 1fr}}@media print{header,.nav,.no-print{display:none!important}body{background:#fff}}</style>`

func (s *Store) authed(r *http.Request) bool {
	c, err := r.Cookie("session")
	if err != nil || c.Value == "" {
		return false
	}
	// Reject path traversal in the token.
	if strings.Contains(c.Value, "/") || strings.Contains(c.Value, ".") {
		return false
	}
	fi, err := os.Stat(filepath.Join(s.sessDir, c.Value))
	if err != nil {
		return false
	}
	return time.Since(fi.ModTime()) < 12*time.Hour
}

func (s *Store) requireAuth(w http.ResponseWriter, r *http.Request) bool {
	if s.authed(r) {
		return true
	}
	http.Redirect(w, r, "/admin/login", http.StatusFound)
	return false
}

func adminHead(w http.ResponseWriter, active string) {
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	nav := func(href, label string) string {
		cls := ""
		if href == active {
			cls = ` class="on"`
		}
		return `<a` + cls + ` href="` + href + `">` + label + `</a>`
	}
	fmt.Fprint(w, `<!DOCTYPE html><html lang="bn"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Hotspot Admin — HX21 (Go)</title>`+adminCSS+`</head><body><header><b>📶 Hotspot Admin — HX21 · Go</b><div class="nav">`+
		nav("/admin/vouchers", "🎟️ Vouchers")+nav("/admin/live", "🟢 Live")+nav("/admin/wifi", "📶 Wi-Fi")+nav("/admin/clients", "👥 Clients / IP")+nav("/admin/macs", "🔒 MAC")+nav("/admin/traffic", "🌐 Traffic")+nav("/admin/payments", "💰 Payments")+nav("/admin/settings", "⚙️ Settings")+`<a href="/admin/logout">Logout</a></div></header><main>`)
}

func adminFoot(w http.ResponseWriter) {
	fmt.Fprint(w, `</main><script>function copyCode(t){if(navigator.clipboard){navigator.clipboard.writeText(t);}else{var i=document.createElement('input');i.value=t;document.body.appendChild(i);i.select();document.execCommand('copy');i.remove();}var e=event.target;var o=e.textContent;e.textContent='✓ Copied';setTimeout(function(){e.textContent=o;},1200);}function filterV(){var q=document.getElementById('vsearch').value.toUpperCase();document.querySelectorAll('#vtable tr[data-code]').forEach(function(r){r.style.display=r.getAttribute('data-code').indexOf(q)>-1?'':'none';});}</script></body></html>`)
}

func (s *Store) adminCards(w http.ResponseWriter) {
	vs := s.loadVouchers()
	unused := 0
	for _, v := range vs {
		if v.First == 0 {
			unused++
		}
	}
	earn, today := 0, 0
	todayPrefix := time.Now().Format("2006-01-02")
	if b, err := os.ReadFile(s.earnings); err == nil {
		for _, line := range strings.Split(string(b), "\n") {
			f := strings.Split(strings.TrimSpace(line), ",")
			if len(f) < 5 || f[4] != "approved" {
				continue
			}
			amt, _ := strconv.Atoi(f[1])
			earn += amt
			if strings.HasPrefix(f[0], todayPrefix) {
				today += amt
			}
		}
	}
	live := "0"
	if out, err := exec.Command("ndsctl", "json").Output(); err == nil {
		// Count clients crudely without a JSON lib: count "mac" occurrences.
		live = strconv.Itoa(strings.Count(string(out), `"mac"`))
		if live == "0" {
			live = strconv.Itoa(strings.Count(string(out), `mac`))
		}
	}
	fmt.Fprintf(w, `<div class="cards"><div class="card">🎟️ Vouchers<b>%d</b><small>%d unused</small></div><div class="card">🟢 Live now<b>%s</b><small>connected users</small></div><div class="card">💰 Today<b>৳%d</b><small>earnings</small></div><div class="card">💰 Total<b>৳%d</b><small>earnings</small></div></div>`, len(vs), unused, live, today, earn)
}

func (s *Store) adminLogin(w http.ResponseWriter, r *http.Request) {
	if r.Method == http.MethodPost {
		_ = r.ParseForm()
		saved := s.readFile(s.passFile, "admin123")
		if r.Form.Get("user") == "admin" && r.Form.Get("pass") == saved {
			tok := randomHex(16)
			_ = os.WriteFile(filepath.Join(s.sessDir, tok), []byte("admin"), 0600)
			http.SetCookie(w, &http.Cookie{Name: "session", Value: tok, Path: "/", HttpOnly: true})
			http.Redirect(w, r, "/admin/vouchers", http.StatusFound)
			return
		}
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		fmt.Fprint(w, `<p style="color:#c00">Wrong login.</p><a href="/admin/login">Try again</a>`)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	fmt.Fprint(w, `<!DOCTYPE html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Admin Login</title><style>body{font-family:system-ui,sans-serif;background:#fff1f3;margin:0}form{max-width:360px;margin:80px auto;background:#fff;padding:28px;border-radius:20px;box-shadow:0 8px 30px rgba(217,52,94,.15)}h2{color:#D9345E}input{width:100%;padding:13px;margin:8px 0;border:2px solid #eee;border-radius:12px;box-sizing:border-box}button{width:100%;padding:13px;background:#D9345E;color:#fff;border:0;border-radius:12px;font-size:17px;font-weight:700}</style></head><body><form method="post" action="/admin/login"><h2>📶 Hotspot Admin (Go)</h2><p><small>Default password is <b>admin123</b> — change it in Settings after first login.</small></p><input name="user" placeholder="Username" value="admin"><input name="pass" type="password" placeholder="Password"><button>Login</button></form></body></html>`)
}

func (s *Store) adminVouchers(w http.ResponseWriter, r *http.Request) {
	if !s.requireAuth(w, r) {
		return
	}
	adminHead(w, "/admin/vouchers")
	s.adminCards(w)
	fmt.Fprint(w, `<div class="box"><h2>🎟️ Vouchers</h2><form method="post" action="/admin/generate"><select name="plan"><option value="1h-5mbps">1 Hour — 5 Mbps — ৳10</option><option value="6h-5mbps">6 Hours — 5 Mbps — ৳20</option><option value="1d-10mbps" selected>1 Day — 10 Mbps — ৳30</option><option value="7d-10mbps">7 Days — 10 Mbps — ৳100</option><option value="30d-10mbps">30 Days — 10 Mbps — ৳300</option></select> <input name="qty" type="number" value="10" min="1" max="200" style="width:90px"> <button>+ Generate</button> <button type="button" class="ghost" onclick="window.print()">🖨️ Print</button></form><input id="vsearch" class="search" placeholder="🔍 Search voucher code…" onkeyup="filterV()"><table id="vtable"><tr><th>Code</th><th>Speed</th><th>Time left</th><th>Bound MAC</th><th>Status</th><th></th></tr>`)
	now := time.Now().Unix()
	for _, v := range s.loadVouchers() {
		st, cls := "unused", "unused"
		left := fmt.Sprintf("%ds", v.Dur)
		if v.First != 0 {
			st, cls = "used", "used"
			rem := int(v.Dur) - int(now-v.First)
			if rem <= 0 {
				left, st, cls = "expired", "expired", "used"
			} else {
				left = fmt.Sprintf("%dh %dm", rem/3600, (rem%3600)/60)
			}
		}
		bound := s.boundMAC(v.Code)
		if bound == "" {
			bound = "-"
		}
		fmt.Fprintf(w, `<tr data-code="%s"><td><b>%s</b></td><td>%d / %d kbps</td><td>%s</td><td>%s</td><td><span class="badge %s">%s</span></td><td><button onclick="copyCode('%s')">Copy</button> <a href="/admin/disable?code=%s">Disable</a></td></tr>`, esc(v.Code), esc(v.Code), v.Down, v.Up, esc(left), esc(bound), cls, st, esc(v.Code), esc(v.Code))
	}
	fmt.Fprint(w, `</table></div>`)
	adminFoot(w)
}

func (s *Store) adminGenerate(w http.ResponseWriter, r *http.Request) {
	if !s.requireAuth(w, r) {
		return
	}
	_ = r.ParseForm()
	qty, _ := strconv.Atoi(r.Form.Get("qty"))
	if qty < 1 {
		qty = 1
	}
	if qty > 200 {
		qty = 200
	}
	plan := r.Form.Get("plan")
	adminHead(w, "/admin/vouchers")
	fmt.Fprintf(w, `<div class="box"><h2>Generated %d vouchers (%s)</h2><table>`, qty, esc(plan))
	for i := 0; i < qty; i++ {
		code := s.addVoucher(plan, "")
		fmt.Fprintf(w, `<tr><td><b>%s</b></td><td><button onclick="copyCode('%s')">Copy</button></td></tr>`, esc(code), esc(code))
	}
	fmt.Fprint(w, `</table><p><a class="btn ghost" href="/admin/vouchers">← Back</a> <button onclick="window.print()">🖨️ Print</button></p></div>`)
	adminFoot(w)
}

func (s *Store) adminDisable(w http.ResponseWriter, r *http.Request) {
	if !s.requireAuth(w, r) {
		return
	}
	code := strings.ToUpper(strings.TrimSpace(r.URL.Query().Get("code")))
	s.disable(code)
	http.Redirect(w, r, "/admin/vouchers", http.StatusFound)
}

func (s *Store) adminLive(w http.ResponseWriter, r *http.Request) {
	if !s.requireAuth(w, r) {
		return
	}
	adminHead(w, "/admin/live")
	s.adminCards(w)
	fmt.Fprint(w, `<div class="box"><h2>🟢 Live Users <small>(auto-refresh 30s)</small></h2><meta http-equiv="refresh" content="30"><pre>`)
	if out, err := exec.Command("ndsctl", "status").Output(); err == nil {
		fmt.Fprint(w, esc(string(out)))
	} else {
		fmt.Fprint(w, "OpenNDS not running / ndsctl not found (expected on a test PC, not on the router).")
	}
	fmt.Fprint(w, `</pre></div>`)
	adminFoot(w)
}

func readLines(p string) [][]string {
	b, err := os.ReadFile(p)
	if err != nil {
		return nil
	}
	var out [][]string
	for _, line := range strings.Split(string(b), "\n") {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		out = append(out, strings.Split(line, ","))
	}
	return out
}

func writeLines(p string, rows [][]string) {
	var sb strings.Builder
	for _, f := range rows {
		sb.WriteString(strings.Join(f, ","))
		sb.WriteString("\n")
	}
	_ = os.WriteFile(p, []byte(sb.String()), 0644)
}

func (s *Store) adminPayments(w http.ResponseWriter, r *http.Request) {
	if !s.requireAuth(w, r) {
		return
	}
	adminHead(w, "/admin/payments")
	s.adminCards(w)
	fmt.Fprint(w, `<div class="box"><h2>💰 Payments / Earnings</h2><table><tr><th>TrxID</th><th>Plan</th><th>Phone</th><th>Status</th><th>Voucher</th><th></th></tr>`)
	for _, f := range readLines(s.payments) {
		for len(f) < 6 {
			f = append(f, "")
		}
		fmt.Fprintf(w, `<tr><td>%s</td><td>%s</td><td>%s</td><td><span class="badge %s">%s</span></td><td><b>%s</b></td><td>`, esc(f[0]), esc(f[1]), esc(f[2]), esc(f[4]), esc(f[4]), esc(f[5]))
		if f[4] == "pending" {
			fmt.Fprintf(w, `<a class="btn" href="/admin/approve?trx=%s">✅ Approve</a> <a class="btn ghost" href="/admin/reject?trx=%s">Reject</a>`, esc(f[0]), esc(f[0]))
		}
		fmt.Fprint(w, `</td></tr>`)
	}
	fmt.Fprint(w, `</table><p><small>Approve → a voucher is auto-generated and linked to the phone.</small></p></div>`)
	adminFoot(w)
}

func (s *Store) adminApprove(w http.ResponseWriter, r *http.Request) {
	if !s.requireAuth(w, r) {
		return
	}
	trx := strings.ToUpper(strings.TrimSpace(r.URL.Query().Get("trx")))
	rows := readLines(s.payments)
	for i, f := range rows {
		if len(f) > 0 && f[0] == trx && len(f) > 4 && f[4] == "pending" {
			plan, phone := f[1], f[2]
			code := s.addVoucher(plan, phone)
			price := planGet(plan).Price
			s.mu.Lock()
			s.appendLine(s.earnings, fmt.Sprintf("%s,%d,bkash/nagad,%s,approved", time.Now().Format("2006-01-02 15:04"), price, trx))
			s.mu.Unlock()
			for len(rows[i]) < 6 {
				rows[i] = append(rows[i], "")
			}
			rows[i][4] = "approved"
			rows[i][5] = code
			writeLines(s.payments, rows)
			w.Header().Set("Content-Type", "text/html; charset=utf-8")
			fmt.Fprintf(w, `Approved — voucher <b>%s</b> for %s. <a href="/admin/payments">Back</a>`, esc(code), esc(phone))
			return
		}
	}
	http.Error(w, "Payment not found", 404)
}

func (s *Store) adminReject(w http.ResponseWriter, r *http.Request) {
	if !s.requireAuth(w, r) {
		return
	}
	trx := strings.ToUpper(strings.TrimSpace(r.URL.Query().Get("trx")))
	rows := readLines(s.payments)
	for i, f := range rows {
		if len(f) > 0 && f[0] == trx {
			for len(rows[i]) < 5 {
				rows[i] = append(rows[i], "")
			}
			rows[i][4] = "rejected"
		}
	}
	writeLines(s.payments, rows)
	http.Redirect(w, r, "/admin/payments", http.StatusFound)
}

func (s *Store) adminSettings(w http.ResponseWriter, r *http.Request) {
	if !s.requireAuth(w, r) {
		return
	}
	if r.Method == http.MethodPost {
		_ = r.ParseForm()
		if v := r.Form.Get("bkash"); v != "" {
			_ = os.WriteFile(s.bkash, []byte(v), 0644)
		}
		if v := r.Form.Get("nagad"); v != "" {
			_ = os.WriteFile(s.nagad, []byte(v), 0644)
		}
		if v := r.Form.Get("newpass"); v != "" {
			_ = os.WriteFile(s.passFile, []byte(v), 0600)
		}
		http.Redirect(w, r, "/admin/settings", http.StatusFound)
		return
	}
	adminHead(w, "/admin/settings")
	s.adminCards(w)
	fmt.Fprintf(w, `<div class="box"><h2>⚙️ Settings</h2><form method="post" action="/admin/settings">bKash number<br><input name="bkash" value="%s"><br>Nagad number<br><input name="nagad" value="%s"><br>New admin password<br><input name="newpass" type="password"><br><br><button>Save</button></form></div>`, esc(s.readFile(s.bkash, "01XXXXXXXXX")), esc(s.readFile(s.nagad, "01XXXXXXXXX")))
	mem := ""
	if b, err := os.ReadFile("/proc/meminfo"); err == nil {
		for _, l := range strings.Split(string(b), "\n") {
			if strings.HasPrefix(l, "MemAvailable") {
				mem = l
			}
		}
	}
	fmt.Fprintf(w, `<div class="box"><h2>🛡️ System health</h2><p>Go binary: one process, ~10 MB RAM. OpenNDS: check with <code>ndsctl status</code> on the router.<br>Free RAM: %s<br><br><a class="btn ghost" href="/admin/backup">📦 Backup router</a> <a class="btn" href="/admin/reboot" onclick="return confirm('Reboot now?')">🔄 Reboot router</a></p></div>`, esc(mem))
	adminFoot(w)
}

func (s *Store) health(w http.ResponseWriter, r *http.Request) {
	vs := s.loadVouchers()
	w.Header().Set("Content-Type", "application/json")
	fmt.Fprintf(w, `{"ok":true,"vouchers":%d,"faskey_set":%v,"time":"%s"}`, len(vs), s.fasKey != "", time.Now().Format(time.RFC3339))
}

// --- Wi-Fi SSIDs (Admin panel) ---
// SAFETY: only SSIDs on network=hotspot can be created / renamed / deleted /
// toggled here. Home Wi-Fi (network=lan) is NEVER touched — it does not even
// get a button. New SSIDs are always open + client-isolated, on the hotspot
// network, so they go through the voucher portal and can never reach LAN.
func validSSID(s string) bool {
	if len(s) < 1 || len(s) > 32 {
		return false
	}
	for _, c := range s {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == ' ' || c == '-' || c == '_' || c == '.') {
			return false
		}
	}
	return true
}

type wifiIface struct {
	Section, Device, SSID, Network, Mode, Disabled string
}

func listWifi() []wifiIface {
	out, err := exec.Command("uci", "show", "wireless").Output()
	if err != nil {
		return nil
	}
	bySec := map[string]map[string]string{}
	var order []string
	for _, line := range strings.Split(string(out), "\n") {
		// wireless.<sec>=wifi-iface  OR  wireless.<sec>.<key>='value'
		if !strings.HasPrefix(line, "wireless.") {
			continue
		}
		rest := strings.TrimPrefix(line, "wireless.")
		if eq := strings.Index(rest, "="); eq > 0 {
			sec, val := rest[:eq], strings.Trim(rest[eq+1:], "'")
			if !strings.Contains(sec, ".") {
				if val == "wifi-iface" {
					if _, ok := bySec[sec]; !ok {
						bySec[sec] = map[string]string{}
						order = append(order, sec)
					}
				}
				continue
			}
			parts := strings.SplitN(sec, ".", 2)
			if _, ok := bySec[parts[0]]; !ok {
				bySec[parts[0]] = map[string]string{}
				order = append(order, parts[0])
			}
			bySec[parts[0]][parts[1]] = val
		}
	}
	var res []wifiIface
	for _, sec := range order {
		m := bySec[sec]
		res = append(res, wifiIface{Section: sec, Device: m["device"], SSID: m["ssid"], Network: m["network"], Mode: m["mode"], Disabled: m["disabled"]})
	}
	return res
}

func wifiReload() { _ = exec.Command("wifi", "reload").Run() }

func (s *Store) adminWifi(w http.ResponseWriter, r *http.Request) {
	if !s.requireAuth(w, r) {
		return
	}
	adminHead(w, "/admin/wifi")
	s.adminCards(w)
	fmt.Fprint(w, `<div class="box"><h2>📶 Wi-Fi SSIDs</h2><p><small>Only hotspot SSIDs can be changed here. Home Wi-Fi (LAN) is protected — no buttons for it. New SSIDs are always <b>open + isolated</b> on the hotspot network, so they go through the voucher portal and can <b>never</b> reach your main network.</small></p><table><tr><th>SSID</th><th>Radio</th><th>Network</th><th>Status</th><th></th></tr>`)
	for _, f := range listWifi() {
		st := "ON"
		if f.Disabled == "1" {
			st = "OFF"
		}
		fmt.Fprintf(w, `<tr><td><b>%s</b></td><td>%s</td><td>%s</td><td><span class="badge %s">%s</span></td><td>`, esc(f.SSID), esc(f.Device), esc(f.Network), map[string]string{"ON": "ok", "OFF": "used"}[st], st)
		if f.Network == "hotspot" {
			fmt.Fprintf(w, `<form style="display:inline" method="post" action="/admin/wifi/toggle"><input type="hidden" name="sec" value="%s"><button class="ghost">%s</button></form> <form style="display:inline" method="post" action="/admin/wifi/rename"><input type="hidden" name="sec" value="%s"><input name="ssid" value="%s" style="width:130px"><button>Rename</button></form> <a class="btn ghost" href="/admin/wifi/delete?sec=%s" onclick="return confirm('Delete this hotspot SSID?')">Delete</a>`, esc(f.Section), map[string]string{"ON": "Turn OFF", "OFF": "Turn ON"}[st], esc(f.Section), esc(f.SSID), esc(f.Section))
		} else {
			fmt.Fprint(w, `<small>home Wi-Fi — protected</small>`)
		}
		fmt.Fprint(w, `</td></tr>`)
	}
	fmt.Fprint(w, `</table></div><div class="box"><h2>＋ Create a new hotspot SSID</h2><form method="post" action="/admin/wifi/create"><input name="ssid" placeholder="New SSID name, e.g. Shopno-5G" required> <select name="radio"><option value="">Auto (first radio)</option>`)
	if out, err := exec.Command("uci", "show", "wireless").Output(); err == nil {
		for _, line := range strings.Split(string(out), "\n") {
			if strings.Contains(line, "=wifi-device") {
				sec := strings.TrimPrefix(strings.SplitN(line, "=", 2)[0], "wireless.")
				fmt.Fprintf(w, `<option value="%s">%s</option>`, esc(sec), esc(sec))
			}
		}
	}
	fmt.Fprint(w, `</select> <button>Create SSID</button></form><p><small>Created on the hotspot network, open, client-isolated. It will auto-on after <code>wifi reload</code>.</small></p></div>`)
	adminFoot(w)
}

func (s *Store) adminWifiCreate(w http.ResponseWriter, r *http.Request) {
	if !s.requireAuth(w, r) {
		return
	}
	_ = r.ParseForm()
	ssid := strings.TrimSpace(r.Form.Get("ssid"))
	radio := strings.TrimSpace(r.Form.Get("radio"))
	if !validSSID(ssid) {
		http.Error(w, "Invalid SSID (1-32 chars, letters/digits/space/-/_/. only)", 400)
		return
	}
	if radio == "" {
		for _, f := range listWifi() {
			if f.Device != "" {
				radio = f.Device
				break
			}
		}
		if radio == "" {
			radio = "radio0"
		}
	}
	// uci add returns the new section name on stdout.
	out, err := exec.Command("uci", "add", "wireless", "wifi-iface").Output()
	if err != nil {
		http.Error(w, "uci add failed: "+err.Error(), 500)
		return
	}
	sec := strings.TrimSpace(string(out))
	set := func(k, v string) { _ = exec.Command("uci", "set", "wireless."+sec+"."+k+"="+v).Run() }
	set("device", radio)
	set("mode", "ap")
	set("ssid", ssid)
	set("encryption", "none")
	set("network", "hotspot")
	set("isolate", "1")
	set("disabled", "0")
	_ = exec.Command("uci", "commit", "wireless").Run()
	wifiReload()
	http.Redirect(w, r, "/admin/wifi", http.StatusFound)
}

func hotspotSection(sec string) bool {
	for _, f := range listWifi() {
		if f.Section == sec && f.Network == "hotspot" {
			return true
		}
	}
	return false
}

func (s *Store) adminWifiDelete(w http.ResponseWriter, r *http.Request) {
	if !s.requireAuth(w, r) {
		return
	}
	sec := r.URL.Query().Get("sec")
	if sec == "" || !hotspotSection(sec) {
		http.Error(w, "Refused: only hotspot SSIDs can be deleted here.", 403)
		return
	}
	_ = exec.Command("uci", "delete", "wireless."+sec).Run()
	_ = exec.Command("uci", "commit", "wireless").Run()
	wifiReload()
	http.Redirect(w, r, "/admin/wifi", http.StatusFound)
}

func (s *Store) adminWifiToggle(w http.ResponseWriter, r *http.Request) {
	if !s.requireAuth(w, r) {
		return
	}
	_ = r.ParseForm()
	sec := r.Form.Get("sec")
	if sec == "" || !hotspotSection(sec) {
		http.Error(w, "Refused: only hotspot SSIDs can be toggled here.", 403)
		return
	}
	cur := ""
	for _, f := range listWifi() {
		if f.Section == sec {
			cur = f.Disabled
		}
	}
	nv := "0"
	if cur != "1" {
		nv = "1"
	}
	_ = exec.Command("uci", "set", "wireless."+sec+".disabled="+nv).Run()
	_ = exec.Command("uci", "commit", "wireless").Run()
	wifiReload()
	http.Redirect(w, r, "/admin/wifi", http.StatusFound)
}

func (s *Store) adminWifiRename(w http.ResponseWriter, r *http.Request) {
	if !s.requireAuth(w, r) {
		return
	}
	_ = r.ParseForm()
	sec, ssid := r.Form.Get("sec"), strings.TrimSpace(r.Form.Get("ssid"))
	if sec == "" || !hotspotSection(sec) || !validSSID(ssid) {
		http.Error(w, "Refused: invalid SSID or not a hotspot SSID.", 400)
		return
	}
	_ = exec.Command("uci", "set", "wireless."+sec+".ssid="+ssid).Run()
	_ = exec.Command("uci", "commit", "wireless").Run()
	wifiReload()
	http.Redirect(w, r, "/admin/wifi", http.StatusFound)
}

// --- Per-user IP / Clients ---
// Every hotspot client ALREADY gets its own unique IP from DHCP on the
// hotspot subnet (e.g. 192.168.10.100-250), separate from LAN 192.168.1.x.
// Firewall blocks hotspot -> LAN, and isolate=1 blocks client -> client.
// This page shows that per-user IP, and lets you pin a FIXED IP to a MAC.
func hotspotBase() string {
	// /etc/hotspot/config line 3 = hotspot gateway IP, e.g. 192.168.10.1
	if b, err := os.ReadFile("/etc/hotspot/config"); err == nil {
		lines := strings.Split(string(b), "\n")
		if len(lines) >= 3 {
			ip := strings.TrimSpace(lines[2])
			if parts := strings.Split(ip, "."); len(parts) == 4 {
				return strings.Join(parts[:3], ".")
			}
		}
	}
	return "192.168.10"
}

func validMAC(m string) bool {
	parts := strings.Split(strings.ToLower(m), ":")
	if len(parts) != 6 {
		return false
	}
	for _, p := range parts {
		if len(p) != 2 {
			return false
		}
		for _, c := range p {
			if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
				return false
			}
		}
	}
	return true
}

func (s *Store) adminClients(w http.ResponseWriter, r *http.Request) {
	if !s.requireAuth(w, r) {
		return
	}
	adminHead(w, "/admin/clients")
	s.adminCards(w)
	base := hotspotBase()
	fmt.Fprintf(w, `<div class="box"><h2>👥 Clients — per-user IP</h2><p><small>Every hotspot user gets their <b>own unique IP</b> on the hotspot subnet (<b>%s.100 – %s.250</b>), separate from your main LAN (192.168.1.x). Firewall <b>blocks hotspot → LAN</b>, and client isolation blocks user → user. So a hotspot user <b>can never access your main network</b> — not by IP, not by name.</small></p><table><tr><th>IP</th><th>MAC</th><th>Hostname</th><th>Expires</th></tr>`, esc(base), esc(base))
	if b, err := os.ReadFile("/tmp/dhcp.leases"); err == nil {
		for _, line := range strings.Split(string(b), "\n") {
			f := strings.Fields(strings.TrimSpace(line))
			if len(f) < 3 {
				continue
			}
			exp, mac, ip := f[0], f[1], f[2]
			host := "-"
			if len(f) >= 4 {
				host = f[3]
			}
			fmt.Fprintf(w, `<tr><td><b>%s</b></td><td>%s</td><td>%s</td><td>%s</td></tr>`, esc(ip), esc(mac), esc(host), esc(exp))
		}
	} else {
		fmt.Fprint(w, `<tr><td colspan="4"><small>No DHCP leases yet (no client connected, or test PC — /tmp/dhcp.leases does not exist here).</small></td></tr>`)
	}
	fmt.Fprintf(w, `</table></div><div class="box"><h2>📌 Pin a fixed IP to a user (by MAC)</h2><form method="post" action="/admin/clients/static"><input name="mac" placeholder="MAC — AA:BB:CC:DD:EE:FF" required> <input name="ip" placeholder="IP — e.g. %s.150" required> <input name="name" placeholder="Name — e.g. Rafi-Phone"> <button>Pin IP</button></form><p><small>Fixed IP must be in the hotspot subnet (%s.x), not .0 / .1 / .255, and not already in use. It takes effect after dnsmasq restarts — the user must reconnect once.</small></p></div>`, esc(base), esc(base))
	adminFoot(w)
}

func (s *Store) adminClientStatic(w http.ResponseWriter, r *http.Request) {
	if !s.requireAuth(w, r) {
		return
	}
	_ = r.ParseForm()
	mac := strings.ToLower(strings.TrimSpace(r.Form.Get("mac")))
	ip := strings.TrimSpace(r.Form.Get("ip"))
	name := strings.TrimSpace(r.Form.Get("name"))
	if !validMAC(mac) {
		http.Error(w, "Invalid MAC (AA:BB:CC:DD:EE:FF)", 400)
		return
	}
	base := hotspotBase()
	if !strings.HasPrefix(ip, base+".") {
		http.Error(w, "IP must be in the hotspot subnet "+base+".x", 400)
		return
	}
	last := strings.TrimPrefix(ip, base+".")
	n, err := strconv.Atoi(last)
	if err != nil || n < 2 || n > 254 {
		http.Error(w, "IP must be "+base+".2 – "+base+".254 (not .0/.1/.255)", 400)
		return
	}
	if name == "" {
		name = "user-" + strings.ReplaceAll(mac, ":", "")
	}
	out, err := exec.Command("uci", "add", "dhcp", "host").Output()
	if err != nil {
		http.Error(w, "uci add failed: "+err.Error(), 500)
		return
	}
	sec := strings.TrimSpace(string(out))
	_ = exec.Command("uci", "set", "dhcp."+sec+".name="+name).Run()
	_ = exec.Command("uci", "set", "dhcp."+sec+".mac="+mac).Run()
	_ = exec.Command("uci", "set", "dhcp."+sec+".ip="+ip).Run()
	_ = exec.Command("uci", "commit", "dhcp").Run()
	_ = exec.Command("/etc/init.d/dnsmasq", "restart").Run()
	http.Redirect(w, r, "/admin/clients", http.StatusFound)
}

// --- MAC management (strict) ---
func (s *Store) adminMacs(w http.ResponseWriter, r *http.Request) {
	if !s.requireAuth(w, r) {
		return
	}
	adminHead(w, "/admin/macs")
	s.adminCards(w)
	fmt.Fprint(w, `<div class="box"><h2>🔒 MAC Management — STRICT</h2><p><small><b>1 voucher = 1 device.</b> First device to use a code is bound to it — any other device with the same code is rejected. A blocked MAC is rejected for every code. Time is wall-clock from first use, re-checked on every login.</small></p><h3>Voucher → Device bindings</h3><table><tr><th>Voucher</th><th>Bound MAC</th><th></th></tr>`)
	for _, row := range readLines(s.macBind) {
		if len(row) < 2 {
			continue
		}
		fmt.Fprintf(w, `<tr><td><b>%s</b></td><td>%s</td><td><a class="btn ghost" href="/admin/macs/unbind?code=%s">Unbind (allow a new device)</a></td></tr>`, esc(row[0]), esc(row[1]), esc(row[0]))
	}
	fmt.Fprint(w, `</table><h3>Blocked MACs</h3><table><tr><th>MAC</th><th></th></tr>`)
	for _, row := range readLines(s.macBlock) {
		if len(row) < 1 || row[0] == "" {
			continue
		}
		fmt.Fprintf(w, `<tr><td><b>%s</b></td><td><a class="btn ghost" href="/admin/macs/unblock?mac=%s">Unblock</a></td></tr>`, esc(row[0]), esc(row[0]))
	}
	fmt.Fprint(w, `</table><form method="post" action="/admin/macs/block"><input name="mac" placeholder="MAC to block — AA:BB:CC:DD:EE:FF" required> <button>⛔ Block MAC</button></form></div><div class="box"><h2>🕒 Recent logins (time + MAC)</h2><table><tr><th>Time</th><th>Code</th><th>MAC</th><th>IP</th><th>Result</th></tr>`)
	rows := readLines(s.sessions)
	if len(rows) > 50 {
		rows = rows[len(rows)-50:]
	}
	for i := len(rows) - 1; i >= 0; i-- {
		f := rows[i]
		for len(f) < 5 {
			f = append(f, "")
		}
		fmt.Fprintf(w, `<tr><td>%s</td><td>%s</td><td>%s</td><td>%s</td><td>%s</td></tr>`, esc(f[0]), esc(f[1]), esc(f[2]), esc(f[3]), esc(f[4]))
	}
	fmt.Fprint(w, `</table></div>`)
	adminFoot(w)
}

func (s *Store) adminMacBlock(w http.ResponseWriter, r *http.Request) {
	if !s.requireAuth(w, r) {
		return
	}
	_ = r.ParseForm()
	mac := strings.ToLower(strings.TrimSpace(r.Form.Get("mac")))
	if !validMAC(mac) {
		http.Error(w, "Invalid MAC (AA:BB:CC:DD:EE:FF)", 400)
		return
	}
	if !s.isBlockedMAC(mac) {
		s.mu.Lock()
		s.appendLine(s.macBlock, mac)
		s.mu.Unlock()
	}
	http.Redirect(w, r, "/admin/macs", http.StatusFound)
}

func (s *Store) adminMacUnblock(w http.ResponseWriter, r *http.Request) {
	if !s.requireAuth(w, r) {
		return
	}
	mac := strings.ToLower(strings.TrimSpace(r.URL.Query().Get("mac")))
	var kept [][]string
	for _, row := range readLines(s.macBlock) {
		if len(row) > 0 && strings.ToLower(row[0]) != mac {
			kept = append(kept, row)
		}
	}
	writeLines(s.macBlock, kept)
	http.Redirect(w, r, "/admin/macs", http.StatusFound)
}

func (s *Store) adminMacUnbind(w http.ResponseWriter, r *http.Request) {
	if !s.requireAuth(w, r) {
		return
	}
	code := strings.ToUpper(strings.TrimSpace(r.URL.Query().Get("code")))
	var kept [][]string
	for _, row := range readLines(s.macBind) {
		if len(row) > 0 && row[0] != code {
			kept = append(kept, row)
		}
	}
	writeLines(s.macBind, kept)
	http.Redirect(w, r, "/admin/macs", http.StatusFound)
}

// --- Traffic: WireGuard / SOCKS5 servers + per-user profiles (Admin import) ---
// LuCI is NOT needed. Admin imports a WG .conf (paste) or adds a SOCKS5
// server (host/port/user/pass). Every import is validated, and every server
// has an alive check. Keys/passwords live in /etc/hotspot/traffic/ chmod 600
// and are NEVER shown in full in the UI.
// Per-user routing: profile is stored per MAC in traffic/profiles.txt and
// applied by openwrt/go/apply-routing.sh (nftables mark + ip rule). If a
// server is dead / not configured, that user falls back to Direct —
// internet never breaks because of a dead tunnel/proxy.
func trafficDir(s *Store) string { return filepath.Join(s.dir, "traffic") }

func (s *Store) trafficFiles() (wgIdx, socksFile, profFile string) {
	d := trafficDir(s)
	_ = os.MkdirAll(filepath.Join(d, "wg"), 0755)
	wgIdx = filepath.Join(d, "wg-servers.txt")
	socksFile = filepath.Join(d, "socks-servers.txt")
	profFile = filepath.Join(d, "profiles.txt")
	for _, f := range []string{wgIdx, socksFile, profFile} {
		if _, err := os.Stat(f); os.IsNotExist(err) {
			_ = os.WriteFile(f, nil, 0600)
		}
	}
	return
}

func validWGKey(k string) bool {
	// WireGuard keys are base64, 44 chars, ending in =.
	if len(k) != 44 || !strings.HasSuffix(k, "=") {
		return false
	}
	_, err := base64.StdEncoding.DecodeString(k)
	return err == nil
}

// parseWGConf extracts PrivateKey, Address, PublicKey, Endpoint, AllowedIPs.
func parseWGConf(conf string) (map[string]string, []string) {
	out := map[string]string{}
	var missing []string
	section := ""
	for _, line := range strings.Split(conf, "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") || strings.HasPrefix(line, ";") {
			continue
		}
		if strings.HasPrefix(line, "[") {
			section = line
			continue
		}
		kv := strings.SplitN(line, "=", 2)
		if len(kv) != 2 {
			continue
		}
		k, v := strings.TrimSpace(kv[0]), strings.TrimSpace(kv[1])
		out[section+"|"+k] = v
	}
	for _, need := range []string{"[Interface]|PrivateKey", "[Peer]|PublicKey", "[Peer]|Endpoint"} {
		if out[need] == "" {
			missing = append(missing, need)
		}
	}
	return out, missing
}

func (s *Store) checkWGAlive(endpoint string) (bool, string) {
	// UDP dial + DNS resolve. This proves the endpoint is reachable, NOT a
	// full WireGuard handshake (that needs `wg show` on the router after the
	// tunnel is up). The UI says so honestly.
	host, port, err := net.SplitHostPort(endpoint)
	if err != nil {
		return false, "bad endpoint (need host:port)"
	}
	if _, err := net.LookupHost(host); err != nil {
		return false, "DNS failed for " + host
	}
	c, err := net.DialTimeout("udp", net.JoinHostPort(host, port), 3*time.Second)
	if err != nil {
		return false, "UDP dial failed: " + err.Error()
	}
	_ = c.Close()
	return true, "endpoint reachable (UDP) — full handshake needs wg up"
}

// testSocks5 does a real SOCKS5 handshake + CONNECT to example.com:80.
// Returns true only if the proxy accepts the CONNECT.
func testSocks5(host string, port int, user, pass string) (bool, string) {
	addr := net.JoinHostPort(host, strconv.Itoa(port))
	c, err := net.DialTimeout("tcp", addr, 5*time.Second)
	if err != nil {
		return false, "TCP connect failed: " + err.Error()
	}
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(5 * time.Second))
	// Greeting: version 5, 1 method (0x00 no-auth, or 0x02 user/pass).
	if user != "" {
		_, _ = c.Write([]byte{0x05, 0x01, 0x02})
	} else {
		_, _ = c.Write([]byte{0x05, 0x01, 0x00})
	}
	buf := make([]byte, 2)
	if _, err := readFull(c, buf); err != nil || buf[0] != 0x05 {
		return false, "bad SOCKS5 greeting reply"
	}
	if buf[1] == 0x02 {
		if user == "" {
			return false, "proxy needs user/pass"
		}
		// Username/password auth (RFC 1929).
		req := []byte{0x01, byte(len(user))}
		req = append(req, []byte(user)...)
		req = append(req, byte(len(pass)))
		req = append(req, []byte(pass)...)
		if _, err := c.Write(req); err != nil {
			return false, "auth write failed"
		}
		if _, err := readFull(c, buf); err != nil || buf[1] != 0x00 {
			return false, "SOCKS5 auth failed"
		}
	} else if buf[1] != 0x00 {
		return false, "proxy refused auth method"
	}
	// CONNECT to example.com:80 (domain type 0x03).
	req := []byte{0x05, 0x01, 0x00, 0x03, byte(len("example.com"))}
	req = append(req, []byte("example.com")...)
	req = append(req, 0x00, 0x50)
	if _, err := c.Write(req); err != nil {
		return false, "CONNECT write failed"
	}
	resp := make([]byte, 10)
	if _, err := readFull(c, resp); err != nil || resp[1] != 0x00 {
		return false, "CONNECT rejected by proxy"
	}
	return true, "SOCKS5 handshake + CONNECT ok"
}

func readFull(c net.Conn, buf []byte) (int, error) {
	n := 0
	for n < len(buf) {
		m, err := c.Read(buf[n:])
		n += m
		if err != nil {
			return n, err
		}
	}
	return n, nil
}

func (s *Store) adminTraffic(w http.ResponseWriter, r *http.Request) {
	if !s.requireAuth(w, r) {
		return
	}
	wgIdx, socksFile, profFile := s.trafficFiles()
	adminHead(w, "/admin/traffic")
	s.adminCards(w)
	fmt.Fprint(w, `<div class="box"><h2>🌐 Traffic — WireGuard / SOCKS5 (Admin import, no LuCI)</h2><p><small>Import a server here, Admin validates it and checks if it is alive. Per-user profile: <b>Direct</b> = normal WAN, <b>WireGuard</b> = all traffic via WG tunnel, <b>SOCKS5</b> = all traffic via proxy. If a server is dead, that user falls back to Direct — internet never breaks.</small></p>`)
	// WG servers
	fmt.Fprint(w, `<h3>WireGuard servers</h3><table><tr><th>Name</th><th>Endpoint</th><th>Public key</th><th>Alive</th><th></th></tr>`)
	for _, f := range readLines(wgIdx) {
		for len(f) < 3 {
			f = append(f, "")
		}
		pk := f[2]
		if len(pk) > 8 {
			pk = pk[:8] + "…"
		}
		fmt.Fprintf(w, `<tr><td><b>%s</b></td><td>%s</td><td>%s</td><td><a class="btn ghost" href="/admin/traffic/check?type=wg&name=%s">Check alive</a></td><td><a class="btn ghost" href="/admin/traffic/wg/delete?name=%s" onclick="return confirm('Delete this WG server?')">Delete</a></td></tr>`, esc(f[0]), esc(f[1]), esc(pk), esc(f[0]), esc(f[0]))
	}
	fmt.Fprint(w, `</table><form method="post" action="/admin/traffic/wg/import"><input name="name" placeholder="Server name — e.g. wg-vps1" required><br><textarea name="conf" rows="8" style="width:100%" placeholder="Paste WireGuard .conf here — [Interface] PrivateKey, Address, [Peer] PublicKey, Endpoint, AllowedIPs"></textarea><br><button>Import WireGuard (.conf paste)</button></form><p><small>Validation: PrivateKey + PublicKey must be 44-char base64, Endpoint must be host:port, AllowedIPs needed. Private key is stored chmod 600 and never shown.</small></p>`)
	// SOCKS servers
	fmt.Fprint(w, `<h3>SOCKS5 servers</h3><table><tr><th>Name</th><th>Host:Port</th><th>User</th><th>Alive</th><th></th></tr>`)
	for _, f := range readLines(socksFile) {
		for len(f) < 4 {
			f = append(f, "")
		}
		fmt.Fprintf(w, `<tr><td><b>%s</b></td><td>%s:%s</td><td>%s</td><td><a class="btn ghost" href="/admin/traffic/check?type=socks&name=%s">Check alive</a></td><td><a class="btn ghost" href="/admin/traffic/socks/delete?name=%s" onclick="return confirm('Delete this SOCKS5 server?')">Delete</a></td></tr>`, esc(f[0]), esc(f[1]), esc(f[2]), esc(f[3]), esc(f[0]), esc(f[0]))
	}
	fmt.Fprint(w, `</table><form method="post" action="/admin/traffic/socks/add"><input name="name" placeholder="Name — e.g. socks1" required> <input name="host" placeholder="Host" required> <input name="port" placeholder="Port — e.g. 1080" required> <input name="user" placeholder="User (optional)"> <input name="pass" type="password" placeholder="Pass (optional)"> <button>Add + Test SOCKS5</button></form><p><small>Test does a real SOCKS5 handshake + CONNECT to example.com:80. If it fails, the server is still saved but marked dead — check the message.</small></p>`)
	// Per-user profiles
	fmt.Fprint(w, `<h3>Per-user traffic profile</h3><table><tr><th>MAC</th><th>Profile</th><th>Server</th></tr>`)
	for _, f := range readLines(profFile) {
		for len(f) < 3 {
			f = append(f, "")
		}
		fmt.Fprintf(w, `<tr><td>%s</td><td>%s</td><td>%s</td></tr>`, esc(f[0]), esc(f[1]), esc(f[2]))
	}
	fmt.Fprint(w, `</table><form method="post" action="/admin/traffic/profile"><input name="mac" placeholder="MAC — AA:BB:CC:DD:EE:FF" required> <select name="profile"><option value="direct">Direct (normal WAN)</option><option value="wireguard">WireGuard</option><option value="socks5">SOCKS5</option></select> <input name="server" placeholder="Server name (for WG/SOCKS5)"> <button>Set profile</button></form><p><small>Applied by <code>apply-routing.sh</code> on the router (nftables mark + ip rule). Run it after changing profiles, or it runs on boot.</small></p></div>`)
	// Show last check result if present
	if msg := r.URL.Query().Get("msg"); msg != "" {
		fmt.Fprintf(w, `<div class="box"><p>%s</p></div>`, esc(msg))
	}
	adminFoot(w)
}

func (s *Store) adminTrafficWGImport(w http.ResponseWriter, r *http.Request) {
	if !s.requireAuth(w, r) {
		return
	}
	_ = r.ParseForm()
	name := strings.TrimSpace(r.Form.Get("name"))
	conf := r.Form.Get("conf")
	if name == "" || strings.ContainsAny(name, "/\\ ") {
		http.Error(w, "Invalid server name (no spaces/slashes)", 400)
		return
	}
	parsed, missing := parseWGConf(conf)
	if len(missing) > 0 {
		http.Error(w, "Invalid .conf — missing: "+strings.Join(missing, ", "), 400)
		return
	}
	if !validWGKey(parsed["[Interface]|PrivateKey"]) || !validWGKey(parsed["[Peer]|PublicKey"]) {
		http.Error(w, "Invalid WireGuard key — must be 44-char base64 ending in =", 400)
		return
	}
	endpoint := parsed["[Peer]|Endpoint"]
	if _, _, err := net.SplitHostPort(endpoint); err != nil {
		http.Error(w, "Invalid Endpoint — need host:port", 400)
		return
	}
	wgIdx, _, _ := s.trafficFiles()
	// Save conf chmod 600, index without private key.
	_ = os.WriteFile(filepath.Join(trafficDir(s), "wg", name+".conf"), []byte(conf), 0600)
	rows := readLines(wgIdx)
	var kept [][]string
	for _, f := range rows {
		if len(f) > 0 && f[0] != name {
			kept = append(kept, f)
		}
	}
	kept = append(kept, []string{name, endpoint, parsed["[Peer]|PublicKey"]})
	writeLines(wgIdx, kept)
	// Alive check now, show result on the traffic page.
	ok, detail := s.checkWGAlive(endpoint)
	msg := "WireGuard " + name + " imported. Alive check: "
	if ok {
		msg += "ALIVE — " + detail
	} else {
		msg += "DEAD — " + detail + " (saved anyway, users fall back to Direct)"
	}
	http.Redirect(w, r, "/admin/traffic?msg="+urlQueryEscape(msg), http.StatusFound)
}

func (s *Store) adminTrafficWGDelete(w http.ResponseWriter, r *http.Request) {
	if !s.requireAuth(w, r) {
		return
	}
	name := r.URL.Query().Get("name")
	wgIdx, _, _ := s.trafficFiles()
	var kept [][]string
	for _, f := range readLines(wgIdx) {
		if len(f) > 0 && f[0] != name {
			kept = append(kept, f)
		}
	}
	writeLines(wgIdx, kept)
	_ = os.Remove(filepath.Join(trafficDir(s), "wg", name+".conf"))
	http.Redirect(w, r, "/admin/traffic", http.StatusFound)
}

func (s *Store) adminTrafficSocksAdd(w http.ResponseWriter, r *http.Request) {
	if !s.requireAuth(w, r) {
		return
	}
	_ = r.ParseForm()
	name, host, user, pass := strings.TrimSpace(r.Form.Get("name")), strings.TrimSpace(r.Form.Get("host")), strings.TrimSpace(r.Form.Get("user")), r.Form.Get("pass")
	port, err := strconv.Atoi(strings.TrimSpace(r.Form.Get("port")))
	if name == "" || host == "" || err != nil || port < 1 || port > 65535 {
		http.Error(w, "Invalid SOCKS5 server (name/host/port)", 400)
		return
	}
	ok, detail := testSocks5(host, port, user, pass)
	_, socksFile, _ := s.trafficFiles()
	rows := readLines(socksFile)
	var kept [][]string
	for _, f := range rows {
		if len(f) > 0 && f[0] != name {
			kept = append(kept, f)
		}
	}
	kept = append(kept, []string{name, host, strconv.Itoa(port), user, pass})
	writeLines(socksFile, kept)
	_ = os.Chmod(socksFile, 0600)
	msg := "SOCKS5 " + name + " saved. Test: "
	if ok {
		msg += "ALIVE — " + detail
	} else {
		msg += "DEAD — " + detail + " (saved anyway, users fall back to Direct)"
	}
	http.Redirect(w, r, "/admin/traffic?msg="+urlQueryEscape(msg), http.StatusFound)
}

func (s *Store) adminTrafficSocksDelete(w http.ResponseWriter, r *http.Request) {
	if !s.requireAuth(w, r) {
		return
	}
	name := r.URL.Query().Get("name")
	_, socksFile, _ := s.trafficFiles()
	var kept [][]string
	for _, f := range readLines(socksFile) {
		if len(f) > 0 && f[0] != name {
			kept = append(kept, f)
		}
	}
	writeLines(socksFile, kept)
	http.Redirect(w, r, "/admin/traffic", http.StatusFound)
}

func (s *Store) adminTrafficProfile(w http.ResponseWriter, r *http.Request) {
	if !s.requireAuth(w, r) {
		return
	}
	_ = r.ParseForm()
	mac := strings.ToLower(strings.TrimSpace(r.Form.Get("mac")))
	profile := strings.TrimSpace(r.Form.Get("profile"))
	server := strings.TrimSpace(r.Form.Get("server"))
	if !validMAC(mac) || (profile != "direct" && profile != "wireguard" && profile != "socks5") {
		http.Error(w, "Invalid MAC or profile", 400)
		return
	}
	if profile != "direct" && server == "" {
		http.Error(w, "WireGuard/SOCKS5 needs a server name", 400)
		return
	}
	_, _, profFile := s.trafficFiles()
	rows := readLines(profFile)
	var kept [][]string
	for _, f := range rows {
		if len(f) > 0 && strings.ToLower(f[0]) != mac {
			kept = append(kept, f)
		}
	}
	kept = append(kept, []string{mac, profile, server})
	writeLines(profFile, kept)
	http.Redirect(w, r, "/admin/traffic", http.StatusFound)
}

func (s *Store) adminTrafficCheck(w http.ResponseWriter, r *http.Request) {
	if !s.requireAuth(w, r) {
		return
	}
	typ, name := r.URL.Query().Get("type"), r.URL.Query().Get("name")
	msg := ""
	if typ == "wg" {
		wgIdx, _, _ := s.trafficFiles()
		for _, f := range readLines(wgIdx) {
			if len(f) >= 2 && f[0] == name {
				ok, detail := s.checkWGAlive(f[1])
				if ok {
					msg = "WireGuard " + name + ": ALIVE — " + detail
				} else {
					msg = "WireGuard " + name + ": DEAD — " + detail
				}
			}
		}
	} else if typ == "socks" {
		_, socksFile, _ := s.trafficFiles()
		for _, f := range readLines(socksFile) {
			if len(f) >= 5 && f[0] == name {
				port, _ := strconv.Atoi(f[2])
				ok, detail := testSocks5(f[1], port, f[3], f[4])
				if ok {
					msg = "SOCKS5 " + name + ": ALIVE — " + detail
				} else {
					msg = "SOCKS5 " + name + ": DEAD — " + detail
				}
			}
		}
	}
	if msg == "" {
		msg = "Server not found: " + name
	}
	http.Redirect(w, r, "/admin/traffic?msg="+urlQueryEscape(msg), http.StatusFound)
}

func main() {
	dir := flag.String("dir", "/etc/hotspot", "hotspot data dir")
	adminAddr := flag.String("admin", "", "admin listen addr, e.g. 192.168.1.1:8080 (empty = :8080, auto free port)")
	fasAddr := flag.String("fas", "", "FAS listen addr, e.g. 192.168.10.1:9090 (empty = :9090)")
	flag.Parse()

	store := NewStore(*dir)

	// FAS mux (portal only)
	fasMux := http.NewServeMux()
	fasMux.HandleFunc("/fas/", store.fasHandler)
	fasMux.HandleFunc("/fas", store.fasHandler)
	fasMux.HandleFunc("/fas/login", store.fasLogin)
	fasMux.HandleFunc("/fas/buy", store.fasBuy)
	fasMux.HandleFunc("/fas/lookup", store.fasLookup)
	fasMux.HandleFunc("/health", store.health)
	fasMux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, "/fas/", http.StatusFound)
	})
	fasListen := *fasAddr
	if fasListen == "" {
		fasListen = ":9090"
	}

	// Admin mux (LAN only — separate listener, separate mux)
	adminMux := http.NewServeMux()
	adminMux.HandleFunc("/admin/login", store.adminLogin)
	adminMux.HandleFunc("/admin/vouchers", store.adminVouchers)
	adminMux.HandleFunc("/admin/generate", store.adminGenerate)
	adminMux.HandleFunc("/admin/disable", store.adminDisable)
	adminMux.HandleFunc("/admin/live", store.adminLive)
	adminMux.HandleFunc("/admin/payments", store.adminPayments)
	adminMux.HandleFunc("/admin/approve", store.adminApprove)
	adminMux.HandleFunc("/admin/reject", store.adminReject)
	adminMux.HandleFunc("/admin/settings", store.adminSettings)
	adminMux.HandleFunc("/admin/wifi", store.adminWifi)
	adminMux.HandleFunc("/admin/wifi/create", store.adminWifiCreate)
	adminMux.HandleFunc("/admin/wifi/delete", store.adminWifiDelete)
	adminMux.HandleFunc("/admin/wifi/toggle", store.adminWifiToggle)
	adminMux.HandleFunc("/admin/wifi/rename", store.adminWifiRename)
	adminMux.HandleFunc("/admin/clients", store.adminClients)
	adminMux.HandleFunc("/admin/clients/static", store.adminClientStatic)
	adminMux.HandleFunc("/admin/macs", store.adminMacs)
	adminMux.HandleFunc("/admin/macs/block", store.adminMacBlock)
	adminMux.HandleFunc("/admin/macs/unblock", store.adminMacUnblock)
	adminMux.HandleFunc("/admin/macs/unbind", store.adminMacUnbind)
	adminMux.HandleFunc("/admin/traffic", store.adminTraffic)
	adminMux.HandleFunc("/admin/traffic/wg/import", store.adminTrafficWGImport)
	adminMux.HandleFunc("/admin/traffic/wg/delete", store.adminTrafficWGDelete)
	adminMux.HandleFunc("/admin/traffic/socks/add", store.adminTrafficSocksAdd)
	adminMux.HandleFunc("/admin/traffic/socks/delete", store.adminTrafficSocksDelete)
	adminMux.HandleFunc("/admin/traffic/profile", store.adminTrafficProfile)
	adminMux.HandleFunc("/admin/traffic/check", store.adminTrafficCheck)
	adminMux.HandleFunc("/admin/logout", func(w http.ResponseWriter, r *http.Request) {
		if c, err := r.Cookie("session"); err == nil {
			_ = os.Remove(filepath.Join(store.sessDir, c.Value))
		}
		http.SetCookie(w, &http.Cookie{Name: "session", Value: "", Path: "/", MaxAge: -1})
		http.Redirect(w, r, "/admin/login", http.StatusFound)
	})
	adminMux.HandleFunc("/admin/backup", func(w http.ResponseWriter, r *http.Request) {
		if !store.requireAuth(w, r) {
			return
		}
		_ = exec.Command("sysupgrade", "-b", "/tmp/hotspot-backup.tar.gz").Run()
		fmt.Fprint(w, `Backup in /tmp/hotspot-backup.tar.gz. <a href="/admin/settings">Back</a>`)
	})
	adminMux.HandleFunc("/admin/reboot", func(w http.ResponseWriter, r *http.Request) {
		if !store.requireAuth(w, r) {
			return
		}
		fmt.Fprint(w, "Rebooting…")
		go func() { time.Sleep(time.Second); _ = exec.Command("reboot").Run() }()
	})
	adminMux.HandleFunc("/health", store.health)
	adminMux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, "/admin/vouchers", http.StatusFound)
	})

	adminListen := *adminAddr
	if adminListen == "" {
		adminListen = ":8080"
	} else {
		// If the requested admin port is busy, pick a free one (same rule as shell).
		if _, portStr, err := net.SplitHostPort(adminListen); err == nil {
			if p, err := strconv.Atoi(portStr); err == nil && !portFree(p) {
				host, _, _ := net.SplitHostPort(adminListen)
				adminListen = net.JoinHostPort(host, strconv.Itoa(findFreePort(p)))
			}
		}
	}
	// Persist the chosen admin port for install.sh / re-runs.
	if _, portStr, err := net.SplitHostPort(adminListen); err == nil {
		_ = os.WriteFile(filepath.Join(*dir, "admin.port"), []byte(portStr), 0644)
	}

	go func() {
		log.Printf("hotspotd FAS portal listening on %s", fasListen)
		if err := http.ListenAndServe(fasListen, fasMux); err != nil {
			log.Printf("FAS server stopped: %v", err)
		}
	}()
	log.Printf("hotspotd admin listening on %s (dir %s)", adminListen, *dir)
	if err := http.ListenAndServe(adminListen, adminMux); err != nil {
		log.Fatalf("admin server: %v", err)
	}
}
