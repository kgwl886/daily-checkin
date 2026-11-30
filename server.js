// Local dashboard server for the daily-checkin tool. Zero dependencies.
//   node server.js            (or double-click ui.bat)
// Serves public/index.html and a small JSON API on http://127.0.0.1:9420
//
// API:
//   GET  /api/state          apps config + per-app stamp + last result + run status
//   POST /api/save           { name, patch }  patch whitelisted fields, persist config
//   POST /api/run            { only?, force? }  run checkin.ps1 (one at a time)
//   GET  /api/runout         live output of the current/last run
//   GET  /api/log?tail=200   tail of logs\checkin.log
const http = require('http');
const fs = require('fs');
const path = require('path');
const { spawn, exec } = require('child_process');

const ROOT = __dirname;
const CFG_PATH = path.join(ROOT, 'apps_config.json');
const LOG_DIR = path.join(ROOT, 'logs');
const LOG_PATH = path.join(LOG_DIR, 'checkin.log');
const SCRIPT = path.join(ROOT, 'checkin.ps1');
const INDEX = path.join(ROOT, 'public', 'index.html');
const PORT = process.env.UI_PORT ? Number(process.env.UI_PORT) : 9420;

const EDITABLE = ['enabled', 'actions', 'done', 'openers', 'refreshAt', 'retries',
  'keepRunning', 'waitSeconds', 'note', 'port', 'bubble', 'webview2', 'lsKey'];

let run = { child: null, running: false, startedAt: null, only: null, force: false, output: '', finishedAt: null, code: null };

const today = () => new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Shanghai', year: 'numeric', month: '2-digit', day: '2-digit' }).format(new Date());
const safeName = (n) => String(n).replace(/[\\/:*?"<>|\s]/g, '_');

function readConfig() {
  return JSON.parse(fs.readFileSync(CFG_PATH, 'utf8'));
}
function writeConfig(cfg) {
  fs.writeFileSync(CFG_PATH, JSON.stringify(cfg, null, 2), 'utf8');
}
function readStamp(app) {
  try { return fs.readFileSync(path.join(LOG_DIR, 'lastrun_' + safeName(app.name) + '.txt'), 'utf8').trim(); }
  catch { return null; }
}
function lastResults(n = 400) {
  // latest "RESULT <app>: ..." line per app
  let lines = [];
  try { lines = fs.readFileSync(LOG_PATH, 'utf8').split(/\r?\n/); } catch { return {}; }
  const map = {};
  for (const ln of lines) {
    const m = ln.match(/^\[[^\]]+\]\s+RESULT\s+(.+?):\s+(.*)$/);
    if (m) map[m[1]] = m[2];
  }
  return map;
}

function appState(a) {
  return {
    name: a.name, enabled: !!a.enabled, port: a.port, exe: a.exe,
    refreshAt: a.refreshAt || '', retries: a.retries || 0, waitSeconds: a.waitSeconds || 50,
    keepRunning: !!a.keepRunning, bubble: !!a.bubble, webview2: !!a.webview2,
    lsKey: a.lsKey || '', note: a.note || '',
    actions: a.actions || [], done: a.done || [], openers: a.openers || [],
    stamp: readStamp(a)
  };
}

function startRun(only, force) {
  if (run.running) return { error: '已有任务在运行，请等它结束' };
  let cmd = `[Console]::OutputEncoding=[System.Text.Encoding]::UTF8; & '${SCRIPT}' -Mode run`;
  if (only) cmd += ` -Only '${String(only).replace(/'/g, "''")}'`;
  if (force) cmd += ' -Force';
  const child = spawn('powershell.exe', ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', cmd], { cwd: ROOT });
  run = { child, running: true, startedAt: new Date(), only: only || null, force: !!force, output: '', finishedAt: null, code: null };
  child.stdout.on('data', d => { run.output += d.toString('utf8'); if (run.output.length > 200000) run.output = run.output.slice(-100000); });
  child.stderr.on('data', d => { run.output += d.toString('utf8'); });
  child.on('exit', (code) => { run.running = false; run.code = code; run.finishedAt = new Date(); });
  child.on('error', (e) => { run.running = false; run.output += '\n[server] spawn error: ' + e.message; run.finishedAt = new Date(); });
  return { ok: true };
}

function serve(res, code, type, body) {
  res.writeHead(code, { 'Content-Type': type + '; charset=utf-8', 'Cache-Control': 'no-store' });
  res.end(body);
}
function json(res, code, obj) { serve(res, code, 'application/json', JSON.stringify(obj)); }

const server = http.createServer((req, res) => {
  const u = new URL(req.url, 'http://127.0.0.1');
  const p = u.pathname;
  try {
    if (p === '/' || p === '/index.html') {
      return serve(res, 200, 'text/html', fs.readFileSync(INDEX));
    }
    if (p === '/api/state' && req.method === 'GET') {
      const cfg = readConfig();
      return json(res, 200, {
        today: today(),
        apps: cfg.apps.map(appState),
        run: { running: run.running, only: run.only, force: run.force, startedAt: run.startedAt, finishedAt: run.finishedAt, code: run.code },
        results: lastResults()
      });
    }
    if (p === '/api/save' && req.method === 'POST') {
      let body = '';
      req.on('data', d => { body += d; if (body.length > 1e6) req.destroy(); });
      req.on('end', () => {
        try {
          const { name, patch } = JSON.parse(body);
          const cfg = readConfig();
          const app = cfg.apps.find(a => a.name === name);
          if (!app) return json(res, 404, { error: 'app not found: ' + name });
          for (const k of EDITABLE) {
            if (k in patch) {
              if (['actions', 'done', 'openers'].includes(k)) {
                const v = patch[k];
                app[k] = Array.isArray(v) ? v : String(v || '').split(/[,，\n]/).map(s => s.trim()).filter(Boolean);
              } else if (['retries', 'waitSeconds', 'port'].includes(k)) {
                app[k] = Number(patch[k]) || 0;
              } else if (['enabled', 'keepRunning', 'bubble', 'webview2'].includes(k)) {
                app[k] = !!patch[k];
              } else {
                app[k] = String(patch[k] || '');
                if (!app[k]) delete app[k];
              }
            }
          }
          writeConfig(cfg);
          return json(res, 200, { ok: true });
        } catch (e) { return json(res, 400, { error: e.message }); }
      });
      return;
    }
    if (p === '/api/run' && req.method === 'POST') {
      let body = '';
      req.on('data', d => { body += d; if (body.length > 1e5) req.destroy(); });
      req.on('end', () => {
        let only = null, force = false;
        try { const b = JSON.parse(body || '{}'); only = b.only || null; force = !!b.force; } catch {}
        const r = startRun(only, force);
        return json(res, r.error ? 409 : 200, r);
      });
      return;
    }
    if (p === '/api/runout' && req.method === 'GET') {
      return serve(res, 200, 'text/plain', run.output || '');
    }
    if (p === '/api/export' && req.method === 'POST') {
      const { spawnSync } = require('child_process');
      const r = spawnSync('powershell.exe', ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command',
        `[Console]::OutputEncoding=[System.Text.Encoding]::UTF8; & '${path.join(ROOT, 'export_skill.ps1')}'`], { cwd: ROOT, encoding: 'utf8', timeout: 60000 });
      const zip = path.join(ROOT, 'dist', 'daily-checkin-skill.zip');
      if (r.status !== 0 || !fs.existsSync(zip)) {
        return json(res, 500, { error: (r.stderr || r.stdout || 'export failed').slice(-400) });
      }
      return json(res, 200, { ok: true, path: zip, kb: Math.round(fs.statSync(zip).size / 1024) });
    }
    if (p === '/api/log' && req.method === 'GET') {
      const tail = Math.min(Number(u.searchParams.get('tail')) || 200, 2000);
      let lines = [];
      try { lines = fs.readFileSync(LOG_PATH, 'utf8').replace(/^\uFEFF/, '').split(/\r?\n/); } catch {}
      return serve(res, 200, 'text/plain', lines.slice(-tail).join('\n'));
    }
    return json(res, 404, { error: 'not found' });
  } catch (e) {
    return json(res, 500, { error: e.message });
  }
});

server.listen(PORT, '127.0.0.1', () => {
  console.log(`checkin UI -> http://127.0.0.1:${PORT}`);
  if (process.env.OPEN_BROWSER !== '0') {
    exec(`start "" http://127.0.0.1:${PORT}`, () => {});
  }
});
