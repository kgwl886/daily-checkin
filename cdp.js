// Chrome DevTools Protocol driver for the daily-checkin tool.
//   node cdp.js <port> --list
//   node cdp.js <port> <targetMatch> --text [max]
//   node cdp.js <port> <targetMatch> --eval <file|expr>
//   node cdp.js <port> <targetMatch> --click "<text>"
//   node cdp.js <port> --signin '<labelsJson>'
const port = process.argv[2];
const match = process.argv[3];
const mode = process.argv[4];
const arg = process.argv[5];
const fs = require('fs');
const q = JSON.stringify;
const done = (c) => setTimeout(() => process.exit(c), 400);

async function listTargets() {
  const r = await fetch(`http://127.0.0.1:${port}/json/list`);
  return await r.json();
}

function connect(url) {
  return new Promise((res, rej) => {
    const ws = new WebSocket(url);
    const timer = setTimeout(() => rej(new Error('ws open timeout')), 8000);
    ws.onopen = () => { clearTimeout(timer); res(ws); };
    ws.onerror = () => { clearTimeout(timer); rej(new Error('ws error')); };
  });
}

function send(ws, id, method, params, timeout) {
  return new Promise((res, rej) => {
    const t = setTimeout(() => rej(new Error('timeout ' + method)), timeout || 20000);
    const h = (ev) => {
      let m;
      try { m = JSON.parse(ev.data); } catch { return; }
      if (m.id === id) {
        clearTimeout(t);
        ws.removeEventListener('message', h);
        if (m.error) rej(new Error(JSON.stringify(m.error)));
        else res(m.result);
      }
    };
    ws.addEventListener('message', h);
    ws.send(JSON.stringify({ id, method, params }));
  });
}

async function evaluate(ws, code, timeout) {
  const r = await send(ws, 1, 'Runtime.evaluate', {
    expression: `(async () => { ${code} })()`,
    awaitPromise: true, returnByValue: true, userGesture: true
  }, timeout);
  if (r.exceptionDetails) {
    const d = r.exceptionDetails.exception ? r.exceptionDetails.exception.description : r.exceptionDetails.text;
    throw new Error('JS: ' + d);
  }
  return r.result.value;
}

async function realClick(ws, x, y) {
  const base = { x, y, button: 'left', clickCount: 1, modifiers: 0 };
  await send(ws, 2, 'Input.dispatchMouseEvent', { type: 'mouseMoved', x, y, button: 'none', modifiers: 0 });
  await new Promise(r => setTimeout(r, 60));
  await send(ws, 3, 'Input.dispatchMouseEvent', Object.assign({ type: 'mousePressed', buttons: 1 }, base));
  await new Promise(r => setTimeout(r, 80));
  await send(ws, 4, 'Input.dispatchMouseEvent', Object.assign({ type: 'mouseReleased', buttons: 0 }, base));
}

// ---- WorkBuddy「Buddy加油站」气泡 ----
// 签到卡渲染在 closed shadow root 里，SCAN_JS 完全看不到；卡片是运营位轮播，
// 签到卡不一定在当前 slide。用 CDP DOM 域穿透 shadow，逐个点轮播圆点，
// 直到当前卡按钮文字含「领取/签到」再真实点击，以 localStorage 键值验证到账。
const BUBBLE_JS = `return JSON.stringify({ has: !!document.querySelector('.daily-checkin'), last: localStorage.getItem('pcfc.lastClaimBjDay'), day: String(Math.floor((Date.now()+8*3600000)/86400000)) })`;

// ---- 通用 localStorage 兜底判定（lsKey）----
// 有些应用签到完成后 UI 立即消失（如 Tuanjie Cowork 卡片倒计时 5s 自动关闭），
// DOM 里扫不到完成态；但应用会把「今天已处理」写入某个 localStorage 键。
// 该键的值里有等于北京时区当天日期（YYYY-MM-DD）的即视为已完成/已处理。
const LS_DONE_JS = (key) => `
const v = localStorage.getItem(${q(key)});
let vals = [];
if (v) { try { const o = JSON.parse(v); vals = Object.values(o).map(String); } catch { vals = [v]; } }
const today = new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Shanghai', year: 'numeric', month: '2-digit', day: '2-digit' }).format(new Date());
return JSON.stringify({ today, vals, has: vals.includes(today) });
`;

async function shadowCard(ws) {
  const doc = await send(ws, 60, 'DOM.getDocument', { depth: -1, pierce: true }, 15000);
  const els = [];
  const fl = (n) => {
    if (n.nodeId && (n.nodeName === 'BUTTON' || n.nodeName === 'DIV')) els.push(n);
    (n.children || []).forEach(fl); (n.shadowRoots || []).forEach(fl);
  };
  fl(doc.root);
  const at = (n, k) => { const a = n.attributes || []; const i = a.indexOf(k); return i >= 0 ? a[i + 1] : ''; };
  const card = { dots: els.filter(n => at(n, 'class') === 'dot') };
  card.go = els.find(n => at(n, 'class') === 'go');
  if (!card.go) return card;
  try { card.goText = (await send(ws, 61, 'DOM.getOuterHTML', { nodeId: card.go.nodeId }, 8000)).outerHTML.replace(/<[^>]*>/g, '').trim(); } catch {}
  return card;
}
async function boxClick(ws, node, minH) {
  const b = await send(ws, 62, 'DOM.getBoxModel', { nodeId: node.nodeId }, 8000);
  const qc = b.model.content;
  const x = Math.round(qc[0] + (qc[2] - qc[0]) / 2);
  const y = Math.round(qc[1] + Math.max(qc[3] - qc[1], minH) / 2);
  await realClick(ws, x, y);
}
async function bubbleClaim(ws, sleep) {
  await send(ws, 50, 'DOM.enable', {}, 8000);
  for (let k = 0; k < 6; k++) {
    const card = await shadowCard(ws);
    if (card.go && /领取|签到/.test(card.goText || '')) {
      // two click attempts with a long poll each: on 2026-12-24 the click
      // landed but the localStorage marker took longer than the first poll,
      // closing the app as UNVERIFIED and losing the day's credits.
      for (let attempt = 0; attempt < 2; attempt++) {
        await boxClick(ws, card.go, 24);
        for (let i = 0; i < (attempt ? 15 : 10); i++) {
          await sleep(1000);
          const r = JSON.parse(await evaluate(ws, BUBBLE_JS, 4000));
          if (r.last === r.day) return 'OK clicked "' + (card.goText || '领取') + '" (bubble)';
        }
      }
      return 'CLICKED "' + card.goText + '" (bubble) UNVERIFIED';
    }
    const dot = (card.dots || [])[k];
    if (!dot) break;
    await boxClick(ws, dot, 6);
    await sleep(700);
  }
  return null;
}

// scan leaf elements, report status + clickable candidates
// oi = index of the opener text to look for (linear chain: openers[0] -> openers[1] -> ... -> actions)
const SCAN_JS = (labels, oi) => `
const L = ${q(labels)};
const oi = ${oi || 0};
const TAGS = ['BUTTON', 'A', 'INPUT', 'LABEL', 'SUMMARY'];
const ROLES = ['button', 'link', 'menuitem', 'menuitemcheckbox', 'menuitemradio', 'tab', 'option', 'checkbox', 'radio', 'switch', 'treeitem'];
const iv = (e, aria) => {
  if (aria) return true; // aria-label/title only ever carry control labels
  if (TAGS.includes(e.tagName)) return true;
  if (ROLES.includes((e.getAttribute('role') || '').toLowerCase())) return true;
  return /button|action-label|action-item|menu-item/.test(String(e.getAttribute('class') || '').toLowerCase());
};
const els = [];
for (const e of document.querySelectorAll('*')) {
  let aria = false;
  let t = Array.from(e.childNodes).filter(n => n.nodeType === 3).map(n => n.textContent).join('').replace(/\\s+/g, ' ').trim();
  if (!t) {
    const kids = e.children.length;
    t = (e.textContent || '').replace(/\\s+/g, ' ').trim();
    if (kids && t) continue;
    if (!t) { t = (e.getAttribute('aria-label') || e.getAttribute('title') || '').replace(/\\s+/g, ' ').trim(); aria = !!t; }
  }
  if (!t || t.length > 32) continue;
  const r = e.getBoundingClientRect();
  if (r.width < 10 || r.height < 6) continue;
  els.push({ t, x: Math.round(r.x + r.width / 2), y: Math.round(r.y + r.height / 2), a: r.width * r.height, iv: iv(e, aria) });
}
const doneHit = els.find(e => L.done.some(d => e.t.includes(d)));
if (doneHit) return JSON.stringify({ s: 'DONE', t: doneHit.t });
const lc = (s) => String(s).toLowerCase();
let acts = els.filter(e => L.actions.some(a => e.t === a || lc(e.t) === lc(a)));
// 模糊兜底只信真实控件（button/a/[role]/aria-label），避免把 AI 聊天回复里
// 含「签到」的整句文本当按钮点掉（Trae CN 曾误点过）
if (!acts.length) acts = els.filter(e => e.iv && e.t.length <= 24 && L.actions.some(a => lc(e.t).includes(lc(a))));
if (!acts.length) {
  const opt = (L.openers || [])[oi];
  const ops = opt ? els.filter(e => e.iv && e.t.toLowerCase().includes(String(opt).toLowerCase())) : [];
  if (!ops.length) return JSON.stringify({ s: 'NOTFOUND' });
  ops.sort((x, y) => x.a - y.a);
  return JSON.stringify({ s: 'OPENER', t: ops[0].t, x: ops[0].x, y: ops[0].y, n: ops.length });
}
acts.sort((x, y) => x.a - y.a);
return JSON.stringify({ s: 'FOUND', t: acts[0].t, x: acts[0].x, y: acts[0].y, n: acts.length });
`;

(async () => {
  try {
    const targets = await listTargets();
    if (match === '--list') {
      for (const t of targets) console.log(`${t.type}\t${t.title}\t${t.url}`);
      return;
    }
    if (match === '--signin') {
      // argv: port --signin <labelsJson | @pathToJson>
      const L = mode.startsWith('@') ? JSON.parse(fs.readFileSync(mode.slice(1), 'utf8')) : JSON.parse(mode);
      L.openers = (L.openers || []).filter(Boolean);
      const sleep = (ms) => new Promise(r => setTimeout(r, ms));
      // Targets are re-listed every round: claim popups often live in an iframe
      // target that only appears AFTER clicking the in-app entry (e.g. Qoder CN
      // rewards center). A one-shot target list never sees it.
      const bad = new Set(); // targets whose ws/evaluate fails (frozen renderers etc.)
      let verdict = 'NOTFOUND';
      let openerIdx = 0;
      let foundHits = 0;
      let finished = false;
      let stagnant = 0; // consecutive rounds with no progress
      for (let round = 0; round < 8 && !finished; round++) {
        const targets = await listTargets();
        const pages = targets.filter(t => t.type === 'page' || (t.type === 'iframe' && /^https?:\/\//.test(t.url || '')));
        let progressed = false;
        for (const t of pages) {
          if (finished) break;
          if (bad.has(t.id)) continue;
          let ws;
          try { ws = await connect(t.webSocketDebuggerUrl); } catch { bad.add(t.id); continue; }
          try {
            for (let pass = 0; pass < 4; pass++) {
              if (L.lsKey) {
                // localStorage 兜底：该键的值里有北京当天日期 → 今天已处理（签到完成或卡片已处理）
                try {
                  const ls = JSON.parse(await evaluate(ws, LS_DONE_JS(L.lsKey), 4000));
                  if (ls.has) { verdict = 'ALREADY [ls]'; finished = true; break; }
                  if (process.env.CDP_DEBUG) console.log(`DBG ls [${t.title || t.url}] today=${ls.today} vals=${ls.vals.length}`);
                } catch (e) { if (process.env.CDP_DEBUG) console.log(`DBG ls err [${t.title || t.url}] ${e.message}`); }
              }
              if (L.bubble) {
                // closed-shadow 气泡应用（WorkBuddy）：先探测/领取气泡，再做常规文字扫描
                try {
                  const st = JSON.parse(await evaluate(ws, BUBBLE_JS, 4000));
                  if (st.last === st.day) { verdict = 'ALREADY [bubble]'; finished = true; break; }
                  if (st.has) {
                    const v = await bubbleClaim(ws, sleep);
                    if (v) { verdict = `${v} [${t.title || t.url}]`; finished = true; break; }
                  }
                } catch (e) { if (process.env.CDP_DEBUG) console.log(`DBG bubble [${t.title || t.url}] ${e.message}`); }
              }
              let raw;
              try { raw = await evaluate(ws, SCAN_JS(L, openerIdx), 6000); }
              catch (e) { bad.add(t.id); throw e; }
              if (process.env.CDP_DEBUG) console.log(`DBG [${t.title || t.url}] round=${round} pass=${pass} raw=${raw}`);
              const res = JSON.parse(raw);
              if (res.s === 'DONE') { verdict = 'ALREADY'; finished = true; break; }
              if (res.s === 'FOUND') {
                foundHits++;
                progressed = true;
                await realClick(ws, res.x, res.y);
                await sleep(2200);
                const after = JSON.parse(await evaluate(ws, SCAN_JS(L, openerIdx), 6000));
                if (after.s === 'DONE') { verdict = `OK [${t.title || t.url}] clicked "${res.t}"`; finished = true; break; }
                if (L.lsKey) {
                  // 完成态 UI 可能瞬间消失（倒计时卡），改用 localStorage 是否新增今天判定
                  try {
                    const ls = JSON.parse(await evaluate(ws, LS_DONE_JS(L.lsKey), 4000));
                    if (ls.has) { verdict = `OK [${t.title || t.url}] clicked "${res.t}" (ls)`; finished = true; break; }
                  } catch {}
                }
                verdict = `CLICKED [${t.title || t.url}] "${res.t}" UNVERIFIED`;
                if (foundHits >= 2) { finished = true; break; }
                continue;
              }
              if (res.s === 'OPENER') {
                openerIdx++;
                progressed = true;
                await realClick(ws, res.x, res.y);
                await sleep(1800);
                continue;
              }
              break; // NOTFOUND on this target
            }
          } catch (e) {
            if (process.env.CDP_DEBUG) console.log(`DBG target err [${t.title || t.url}] ${e.message}`);
          }
          try { ws.close(); } catch {}
        }
        if (!finished && !progressed) {
          stagnant++;
          // 连续 3 轮毫无进展且没有待点入口、没点过按钮 → UI 已静止，
          // 继续扫完剩余轮次只是烧时间（NOTFOUND 应用一轮 ~3s）。若点击过
          // 按钮（foundHits>0）或还有 openers 没点（openerIdx>0），仍保留
          // 全部轮次等弹窗/iframe 出现。
          if (stagnant >= 3 && openerIdx === 0 && foundHits === 0) break;
          await sleep(2500); // give new targets time to appear
        } else if (!finished) {
          stagnant = 0;
        }
      }
      console.log(verdict);
      done(0);
      return;
    }
    let t;
    if (/^#\d+$/.test(match)) t = targets[parseInt(match.slice(1), 10)];
    else t = targets.find(x => (x.title || '').includes(match) || (x.url || '').includes(match));
    if (!t) { console.log('NOTARGET ' + match); done(2); return; }
    const ws = await connect(t.webSocketDebuggerUrl);
    if (mode === '--text') {
      const n = parseInt(arg || '0', 10) || 0;
      const v = await evaluate(ws, `let s = document.body.innerText.replace(/\\n{2,}/g, '\\n'); return ${n} ? s.slice(0,${n}) : s;`);
      console.log(v);
    } else if (mode === '--eval') {
      let code = arg;
      if (fs.existsSync(code)) code = fs.readFileSync(code, 'utf8');
      const v = await evaluate(ws, code);
      console.log(typeof v === 'string' ? v : JSON.stringify(v, null, 1));
    } else if (mode === '--click') {
      const hit = await evaluate(ws, `
        const els = [];
        for (const e of document.querySelectorAll('button,[role=button],a,[role=menuitem]')) {
          const t = (e.innerText || e.getAttribute('aria-label') || '').replace(/\\s+/g, ' ').trim();
          if (!t || !t.includes(${q(arg)})) continue;
          const r = e.getBoundingClientRect();
          if (r.width < 2) continue;
          els.push({ x: Math.round(r.x + r.width / 2), y: Math.round(r.y + r.height / 2), t, a: r.width * r.height });
        }
        if (!els.length) return null;
        els.sort((a, b) => a.a - b.a);
        return els[0];`);
      if (!hit) { console.log('NOHIT ' + arg); done(4); }
      await realClick(ws, hit.x, hit.y);
      console.log(`CLICKED ${hit.t} @(${hit.x},${hit.y})`);
    }
    ws.close();
    done(0);
  } catch (e) {
    console.log('ERR ' + e.message);
    done(3);
  }
})();
