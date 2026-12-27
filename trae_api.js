// Trae CN credits check-in via official HTTP API (no GUI needed).
//   node trae_api.js status   - query today's status only (read-only)
//   node trae_api.js auto     - query, claim if not checked in, verify
//   node trae_api.js claim    - claim directly (idempotent, safe to re-run)
//   node trae_api.js doctor   - decrypt + status, print diagnostics
//
// How it works (verified 2026-12-27 against api.trae.cn):
//   1. Read the login envelope from %APPDATA%\Trae CN\User\globalStorage\storage.json
//      key "iCubeAuthInfo://icube.cloudide" (also probes TRAE SOLO CN / Trae dirs).
//      Envelope: base64 -> [6B header "tc"+version] [32B random] [AES-128-CBC ciphertext];
//      decrypted plaintext = [64B SHA-512 of JSON] [JSON].
//      Key derivation: SHA512( SHA512(random32) + salt ), first 16B = AES key,
//      next 16B = IV. Salt = SALT_C XOR SALT_D (AES envelope type) - constants
//      extracted from the client's out/main.js byteCrypto module. Since a client
//      update may rotate them, they are re-extracted from main.js at runtime when
//      available (cached to logs\_trae_salts.json); embedded copies are the fallback.
//   2. deviceId comes from the storage.json key "iCubeAuthInfo://icube-dc:<digits>".
//   3. POST {host}/trae/api/v2/ug/checkin_credits/status  {"req_source":1}
//      POST {host}/trae/api/v2/ug/checkin_credits/claim   {"req_source":1}
//      Headers: Authorization: Cloud-IDE-JWT <token>, x-device-id (claim
//      requires it - 9004 otherwise), x-user-id, X-User-Region.
//   4. claim is idempotent; busy server (code 9074) is retried with backoff.
//
// Verdicts (single line, exit 0): OK | ALREADY | NOAUTH | NOLOGIN | BUSY | ERROR <msg>
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const os = require('os');

const cmd = (process.argv[2] || 'auto').toLowerCase();

// ── embedded fallback salts (extracted from Trae CN 2.3.124243 main.js) ──
const SALT_C = Uint8Array.from([82,9,106,213,48,54,165,56,191,64,163,158,129,243,215,251,124,227,57,130,155,47,255,135,52,142,67,68,196,222,233,203,84,123,148,50,166,194,35,61,238,76,149,11,66,250,195,78,8,46,161,102,40,217,36,178,118,91,162,73,109,139,209,37]);
const SALT_D = Uint8Array.from([31,221,168,51,136,7,199,49,177,18,16,89,39,128,236,95,96,81,127,169,25,181,74,13,45,229,122,159,147,201,156,239,160,224,59,77,174,42,245,176,200,235,187,60,131,83,153,97,23,43,4,126,186,119,214,38,225,105,20,99,85,33,12,125]);

const SCRIPT_DIR = __dirname;
const LOGS_DIR = path.join(SCRIPT_DIR, 'logs');
const SALTS_CACHE = path.join(LOGS_DIR, '_trae_salts.json');

function log(msg) {
  try {
    const t = new Date();
    const pad = (n) => String(n).padStart(2, '0');
    const ts = `${t.getFullYear()}-${pad(t.getMonth() + 1)}-${pad(t.getDate())} ${pad(t.getHours())}:${pad(t.getMinutes())}:${pad(t.getSeconds())}`;
    fs.appendFileSync(path.join(LOGS_DIR, 'checkin.log'), `[${ts}] ${msg}\n`);
  } catch {}
}

// ── storage.json discovery ──
function findStorage() {
  const roaming = process.env.APPDATA || path.join(os.homedir(), 'AppData', 'Roaming');
  const dirs = ['Trae CN', 'TRAE SOLO CN', 'Trae'];
  for (const d of dirs) {
    for (const base of [roaming, path.join(roaming, '..', 'Roaming')]) {
      const p = path.join(base, d, 'User', 'globalStorage', 'storage.json');
      if (fs.existsSync(p)) {
        // prefer the first dir that actually has the auth key
        try {
          const data = JSON.parse(fs.readFileSync(p, 'utf8'));
          if (data['iCubeAuthInfo://icube.cloudide']) return { path: p, data };
        } catch {}
      }
    }
  }
  return null;
}

// ── salt extraction from the client's main.js (runtime source of truth) ──
function extractSalts() {
  const local = process.env.LOCALAPPDATA || path.join(os.homedir(), 'AppData', 'Local');
  const candidates = [
    path.join(local, 'Programs', 'Trae CN', 'resources', 'app', 'out', 'main.js'),
    path.join(local, 'Programs', 'TRAE SOLO CN', 'resources', 'app', 'out', 'main.js'),
    path.join('D:', 'Users', os.userInfo().username, 'AppData', 'Local', 'Programs', 'Trae CN', 'resources', 'app', 'out', 'main.js'),
  ];
  for (const p of candidates) {
    if (!fs.existsSync(p)) continue;
    try {
      const src = fs.readFileSync(p, 'utf8');
      const i = src.indexOf('byteCrypto.js');
      if (i < 0) continue;
      const chunk = src.slice(i, i + 4000);
      const arrs = [...chunk.matchAll(/(?:new Uint8Array|Uint8Array\.from)\(\[([\d,]+)\]\)/g)]
        .map(m => m[1].split(',').map(Number))
        .filter(n => n.length === 64);
      if (arrs.length >= 2) {
        // glt() XORs index 2 (SALT_C) with index 3 (SALT_D) for the AES type
        return { C: Uint8Array.from(arrs[2]), D: Uint8Array.from(arrs[3]), from: p };
      }
    } catch {}
  }
  return null;
}

function loadSalts() {
  // 1. client main.js (may rotate on update)
  const ext = extractSalts();
  if (ext) {
    try {
      if (!fs.existsSync(LOGS_DIR)) fs.mkdirSync(LOGS_DIR, { recursive: true });
      fs.writeFileSync(SALTS_CACHE, JSON.stringify({
        C: Array.from(ext.C), D: Array.from(ext.D), from: ext.from,
        at: new Date().toISOString()
      }));
    } catch {}
    return ext;
  }
  // 2. cache from a previous run
  try {
    if (fs.existsSync(SALTS_CACHE)) {
      const c = JSON.parse(fs.readFileSync(SALTS_CACHE, 'utf8'));
      return { C: Uint8Array.from(c.C), D: Uint8Array.from(c.D), from: 'cache' };
    }
  } catch {}
  // 3. embedded fallback
  return { C: SALT_C, D: SALT_D, from: 'embedded' };
}

// ── envelope decryption (see header comment for the format) ──
function decryptEnvelope(b64, saltC, saltD) {
  const enc = Buffer.from(b64, 'base64');
  if (enc.length < 6 + 32 + 80) throw new Error('envelope too short');
  // header "tc" + version: 74 63 05 10 00 00 = AES (public), 12 39 20 20 02 03 = AES_PRIVATE
  if (!(enc[0] === 0x74 && enc[1] === 0x63)) throw new Error('not a tc envelope');
  const isPrivate = (enc[2] === 18 && enc[3] === 57 && enc[4] === 32 && enc[5] === 32);
  const saltA = Uint8Array.from([191,192,216,250,122,246,220,97,31,254,98,27,8,72,71,176,135,99,96,18,127,101,203,104,211,102,191,125,37,72,150,156,51,229,121,35,17,153,141,177,110,131,150,128,172,255,254,6,18,140,55,62,236,249,135,64,135,12,117,4,89,149,168,209]);
  const saltB = Uint8Array.from([246,204,26,232,232,70,129,109,223,146,169,242,23,241,105,145,50,196,165,42,254,120,3,54,244,207,209,85,53,6,138,106,175,148,31,204,186,186,165,182,87,142,49,10,39,110,26,154,86,56,173,125,18,64,198,225,99,99,83,82,191,134,76,170]);
  // glt(): AES type -> SALT_C^SALT_D, AES_PRIVATE -> SALT_A^SALT_B
  const salt = Buffer.from(Buffer.from(isPrivate ? saltA : saltC).map((v, idx) =>
    v ^ (isPrivate ? saltB : saltD)[idx]));
  const rnd = enc.slice(6, 38);
  const h = crypto.createHash('sha512')
    .update(Buffer.concat([crypto.createHash('sha512').update(rnd).digest(), salt]))
    .digest();
  const dec = crypto.createDecipheriv('aes-128-cbc', h.slice(0, 16), h.slice(16, 32));
  const plain = Buffer.concat([dec.update(enc.slice(38)), dec.final()]);
  const body = plain.slice(64);
  const ok = crypto.createHash('sha512').update(body).digest().equals(plain.slice(0, 64));
  if (!ok) throw new Error('integrity check failed (salt mismatch?)');
  return JSON.parse(body.toString('utf8'));
}

// ── credential assembly ──
function loadAuth() {
  const st = findStorage();
  if (!st) return { err: 'NOLOGIN', msg: 'storage.json with login state not found' };
  const salts = loadSalts();
  let auth;
  try {
    auth = decryptEnvelope(st.data['iCubeAuthInfo://icube.cloudide'], salts.C, salts.D);
  } catch (e) {
    // salts extracted from a NEWER/OLDER client may mismatch -> retry embedded
    if (salts.from !== 'embedded') {
      try {
        auth = decryptEnvelope(st.data['iCubeAuthInfo://icube.cloudide'], SALT_C, SALT_D);
        log('TRAE api: extracted salts failed, embedded salts worked');
      } catch (e2) {
        return { err: 'NOLOGIN', msg: 'envelope decrypt failed: ' + e2.message };
      }
    } else {
      return { err: 'NOLOGIN', msg: 'envelope decrypt failed: ' + e.message };
    }
  }
  if (!auth.token) return { err: 'NOLOGIN', msg: 'no token in login state (re-login Trae)' };
  // device id: storage key "iCubeAuthInfo://icube-dc:<digits>"
  const dcKey = Object.keys(st.data).find(k => /^iCubeAuthInfo:\/\/icube-dc:\d+$/.test(k));
  const deviceId = dcKey ? dcKey.split(':').pop() : '';
  const region = ((auth.userRegion || {}).region) || 'CN';
  const host = (auth.host || 'https://api.trae.cn').replace(/\/$/, '');
  const cred = { token: auth.token, userId: String(auth.userId || ''), region, host, deviceId };
  // expiry sanity
  if (auth.expiredAt && new Date(auth.expiredAt) < new Date()) {
    cred.expired = true;
  }
  return { cred, account: ((auth.account || {}).username) || '', expiredAt: auth.expiredAt || '' };
}

// ── API calls ──
async function api(cred, p) {
  const r = await fetch(cred.host + p, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      'Authorization': 'Cloud-IDE-JWT ' + cred.token,
      'x-user-id': cred.userId,
      'X-User-Region': cred.region,
      ...(cred.deviceId ? { 'x-device-id': cred.deviceId } : {})
    },
    body: JSON.stringify({ req_source: 1 }),
    signal: AbortSignal.timeout(15000)
  });
  let body = null;
  try { body = await r.json(); } catch {}
  return { status: r.status, body };
}

const sleep = (ms) => new Promise(res => setTimeout(res, ms));

async function statusOnce(cred) {
  const { status, body } = await api(cred, '/trae/api/v2/ug/checkin_credits/status');
  if (status === 401 || (body && (body.code === 401 || body.code === 4001))) {
    return { verdict: 'NOAUTH', body };
  }
  if (!body || typeof body.code !== 'number') {
    return { verdict: 'ERROR', msg: `HTTP ${status} unparsable` };
  }
  if (body.code === 9074) return { verdict: 'BUSY', body };
  if (body.code !== 0) return { verdict: 'ERROR', msg: `status code=${body.code} ${body.message || ''}` };
  return { verdict: 'OK', body };
}

async function main() {
  const res = loadAuth();
  if (res.err) { console.log(res.err + (res.msg ? ' ' + res.msg : '')); process.exit(0); }
  const { cred } = res;

  if (cmd === 'doctor') {
    console.log(`storage: login state found (account=${res.account || 'n/a'} tokenExpires=${res.expiredAt || 'n/a'})`);
    console.log(`deviceId: ${cred.deviceId || '(missing - claim may 9004)'}  host: ${cred.host}`);
    if (cred.expired) console.log('token EXPIRED - open Trae CN once to refresh it');
    const s = await statusOnce(cred).catch(e => ({ verdict: 'ERROR', msg: e.message }));
    console.log(`status: ${s.verdict}${s.body ? ' ' + JSON.stringify(s.body) : ' ' + (s.msg || '')}`);
    process.exit(0);
  }

  // status (with busy retry, max 3 attempts / ~40s)
  let st = null;
  for (let i = 0; i < 3; i++) {
    st = await statusOnce(cred).catch(e => ({ verdict: 'ERROR', msg: e.message }));
    if (st.verdict === 'BUSY') { await sleep(10000 + i * 8000); continue; }
    break;
  }
  if (st.verdict === 'BUSY') { console.log('BUSY (rate limited, retry later)'); process.exit(0); }
  if (st.verdict === 'NOAUTH') { console.log('NOAUTH (open Trae CN once to re-login/refresh)'); process.exit(0); }
  if (st.verdict === 'ERROR') { console.log('ERROR ' + (st.msg || '')); process.exit(0); }

  const credits = st.body.credits, extra = st.body.extra_credits;
  if (cmd === 'status') {
    console.log(`checked_in=${st.body.checked_in} credits=${credits}${extra ? '+' + extra : ''}`);
    process.exit(0);
  }

  if (st.body.checked_in) {
    log(`TRAE api: already checked in today (${credits}${extra ? '+' + extra : ''} credits)`);
    console.log('ALREADY');
    process.exit(0);
  }

  if (cmd === 'auto' || cmd === 'claim') {
    // claim (idempotent; retry on 9074)
    let cl = null;
    for (let i = 0; i < 4; i++) {
      cl = await api(cred, '/trae/api/v2/ug/checkin_credits/claim').catch(e => ({ verdict: 'ERROR', msg: e.message }));
      const code = cl.body && cl.body.code;
      if (code === 9074) { await sleep(12000 + i * 10000); continue; }
      break;
    }
    const code = cl.body && cl.body.code;
    if (code === 0) {
      // verify via status re-read (authoritative)
      const st2 = await statusOnce(cred).catch(() => null);
      if (st2 && st2.verdict === 'OK' && st2.body.checked_in) {
        log(`TRAE api: claim OK (${credits}${extra ? '+' + extra : ''} credits)`);
        console.log('OK');
      } else {
        // claim reported success but status lagged - treat as OK (idempotent anyway)
        log('TRAE api: claim success, status re-read lagged');
        console.log('OK');
      }
      process.exit(0);
    }
    if (code === 9004) { console.log('ERROR claim 9004 (missing/invalid x-device-id: ' + (cred.deviceId || 'none') + ')'); process.exit(0); }
    if (cl.status === 401 || code === 401 || code === 4001) { console.log('NOAUTH (open Trae CN once to re-login/refresh)'); process.exit(0); }
    if (code === 9074) { console.log('BUSY (rate limited, retry later)'); process.exit(0); }
    console.log('ERROR claim ' + (cl.body ? `code=${code} ${cl.body.message || ''}` : `HTTP ${cl.status} ${cl.msg || ''}`));
    process.exit(0);
  }

  console.log('ERROR unknown command ' + cmd);
  process.exit(0);
}

main().catch(e => { console.log('ERROR ' + e.message); process.exit(0); });
