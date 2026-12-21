// Viewport-exact screenshots of the running ANJZ window via Electron's DevTools protocol.
// Second source next to the real Windows window captures in capture.ps1.
import { mkdirSync, writeFileSync, appendFileSync } from 'node:fs';
import { createRequire } from 'node:module';

const port = process.argv[2] || '9222';
const outDir = process.argv[3] || 'out/shots';
const sizes = [[1440, 813], [1920, 1080], [1366, 768], [1280, 720]];
const sleep = ms => new Promise(r => setTimeout(r, ms));

mkdirSync(outDir, { recursive: true });
const logFile = `${outDir}/cdp-log.txt`;
const log = (...a) => {
  const line = `[cdp ${new Date().toISOString().slice(11, 19)}] ${a.join(' ')}`;
  console.log(line);
  try { appendFileSync(logFile, line + '\n'); } catch {}
};

let WS = globalThis.WebSocket;
if (!WS) {
  try {
    const require = createRequire(import.meta.url);
    WS = require('ws');
    log('using the ws package (no global WebSocket in this node)');
  } catch (e) {
    log('no WebSocket implementation available: ' + e.message);
    process.exit(0);
  }
}

class Cdp {
  constructor(ws) {
    this.ws = ws; this.id = 0; this.pending = new Map();
    ws.addEventListener('message', ev => {
      let m; try { m = JSON.parse(ev.data); } catch { return; }
      if (m.id && this.pending.has(m.id)) {
        const { res, rej } = this.pending.get(m.id); this.pending.delete(m.id);
        m.error ? rej(new Error(JSON.stringify(m.error))) : res(m.result);
      }
    });
  }
  send(method, params = {}) {
    const id = ++this.id;
    return new Promise((res, rej) => {
      this.pending.set(id, { res, rej });
      this.ws.send(JSON.stringify({ id, method, params }));
      setTimeout(() => { if (this.pending.has(id)) { this.pending.delete(id); rej(new Error('timeout ' + method)); } }, 20000);
    });
  }
}

function openWs(url) {
  return new Promise((res, rej) => {
    const ws = new WS(url);
    const ok = () => res(ws);
    const bad = e => rej(new Error('ws error: ' + (e && e.message ? e.message : e)));
    if (typeof ws.addEventListener === 'function') {
      ws.addEventListener('open', ok);
      ws.addEventListener('error', bad);
    } else {
      ws.on('open', ok); ws.on('error', bad);
    }
  });
}

try {
  let targets = [];
  for (let i = 0; i < 25; i++) {
    try {
      const r = await fetch(`http://127.0.0.1:${port}/json/list`);
      targets = await r.json();
      log('targets:', targets.map(t => `${t.type}:${t.url}`).join(' | ').slice(0, 400));
      if (targets.some(t => t.type === 'page')) break;
    } catch (e) { log('devtools not listening yet:', e.message); }
    await sleep(2000);
  }
  const page = targets.find(t => t.type === 'page' && /index\.html/i.test(t.url || '')) || targets.find(t => t.type === 'page');
  if (!page) { log('no page target found'); process.exit(0); }
  log('capturing target:', page.url);
  const ws = await openWs(page.webSocketDebuggerUrl);
  const cdp = new Cdp(ws);
  await cdp.send('Page.enable');
  const info = await cdp.send('Runtime.evaluate', {
    expression: 'JSON.stringify({w: innerWidth, h: innerHeight, dpr: devicePixelRatio, ua: navigator.userAgent})',
    returnByValue: true
  });
  log('page says:', info.result && info.result.value);
  const ui = await cdp.send('Runtime.evaluate', {
    expression: 'document.body ? document.body.innerText : ""',
    returnByValue: true
  });
  const uiText = (ui.result && ui.result.value) || '';
  writeFileSync(`${outDir}/app-ui.txt`, uiText);
  log('app UI text length:', uiText.length);
  const versionHits = uiText.split('\n').filter(l => /\b16[0-9]\b|\u0622\u062e\u0631 \u0646\u0633\u062e\u0629|\u062a\u062d\u062f\u064a\u062b/i.test(l)).slice(0, 20);
  log('version/update lines:', JSON.stringify(versionHits));

  for (const [w, h] of sizes) {
    await cdp.send('Emulation.setDeviceMetricsOverride', { width: w, height: h, deviceScaleFactor: 1, mobile: false });
    await sleep(1800);
    const shot = await cdp.send('Page.captureScreenshot', { format: 'png', captureBeyondViewport: false });
    writeFileSync(`${outDir}/cdp-${w}x${h}.png`, Buffer.from(shot.data, 'base64'));
    log(`saved cdp-${w}x${h}.png`);
  }
  // ---- panels: assistant tab, then the update check ----
  await cdp.send('Emulation.setDeviceMetricsOverride', { width: 1440, height: 813, deviceScaleFactor: 1, mobile: false });
  await sleep(800);

  const shotNow = async (name) => {
    const s2 = await cdp.send('Page.captureScreenshot', { format: 'png', captureBeyondViewport: false });
    writeFileSync(`${outDir}/${name}.png`, Buffer.from(s2.data, 'base64'));
    log('saved', `${name}.png`);
  };

  await cdp.send('Runtime.evaluate', { expression: "document.getElementById('gear').classList.remove('hide'); if (typeof openGear === 'function') openGear('assistant');" });
  await sleep(1500);
  await shotNow('panel-assistant');
  const asst = await cdp.send('Runtime.evaluate', { expression: "document.getElementById('gearBody') ? document.getElementById('gearBody').innerText : ''", returnByValue: true });
  writeFileSync(`${outDir}/panel-assistant.txt`, (asst.result && asst.result.value) || '');
  log('assistant panel text length:', ((asst.result && asst.result.value) || '').length);

  await cdp.send('Runtime.evaluate', { expression: "if (typeof openGear === 'function') openGear('upd');" });
  let upText = '';
  for (let i = 0; i < 40; i++) {
    await sleep(1000);
    const r = await cdp.send('Runtime.evaluate', { expression: "var e=document.getElementById('upOut'); e ? e.textContent : ''", returnByValue: true });
    upText = (r.result && r.result.value) || '';
    if (upText && !/بفحص/.test(upText)) break;
  }
  writeFileSync(`${outDir}/update-check.txt`, upText);
  log('update check says:', upText);
  await shotNow('panel-update');

  ws.close();
  process.exit(0);
} catch (e) {
  log('failed:', e.message);
  process.exit(0);
}
