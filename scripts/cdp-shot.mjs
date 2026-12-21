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
  // ---- panels: open settings by clicking its real control, then the update check ----
  await cdp.send('Emulation.setDeviceMetricsOverride', { width: 1440, height: 813, deviceScaleFactor: 1, mobile: false });
  await sleep(800);

  const shotNow = async (name) => {
    const s2 = await cdp.send('Page.captureScreenshot', { format: 'png', captureBeyondViewport: false });
    writeFileSync(`${outDir}/${name}.png`, Buffer.from(s2.data, 'base64'));
    log('saved', `${name}.png`);
  };
  const evalJs = async (expr, awaitPromise = false) => {
    const r = await cdp.send('Runtime.evaluate', { expression: expr, returnByValue: true, awaitPromise });
    return r.result ? r.result.value : undefined;
  };

  // a compact map of the UI so the next run can target real controls
  const domMap = await evalJs(`(() => {
    const out = [];
    document.querySelectorAll('[id],[role=button],button,[title],[aria-label]').forEach(e => {
      const r = e.getBoundingClientRect();
      if (r.width === 0 || r.height === 0) return;
      out.push([e.tagName.toLowerCase(), e.id || '', (e.getAttribute('title') || e.getAttribute('aria-label') || '').slice(0, 30), (e.innerText || '').replace(/\\s+/g, ' ').slice(0, 30), Math.round(r.x), Math.round(r.y), Math.round(r.width), Math.round(r.height)].join(' | '));
    });
    return out.join('\\n');
  })()`);
  writeFileSync(`${outDir}/dom-map.txt`, domMap || '');
  log('dom map lines:', (domMap || '').split('\n').length);

  // the app's own update check, through its own bridge (same call the settings panel makes)
  let bridge = '';
  try {
    bridge = await evalJs("window.anjzBrowser && window.anjzBrowser.srcCheck ? window.anjzBrowser.srcCheck().then(r => JSON.stringify(r)) : 'no-srcCheck-bridge'", true);
  } catch (e) { bridge = 'bridge-error: ' + e.message; }
  writeFileSync(`${outDir}/update-check.txt`, String(bridge));
  log('srcCheck says:', bridge);

  // open settings the way a user does: click the control that mentions settings / gear
  const opened = await evalJs(`(() => {
    const cands = [...document.querySelectorAll('[id],[title],[aria-label],[data-act],[data-tab]')].filter(e => {
      const r = e.getBoundingClientRect();
      if (r.width === 0 || r.height === 0) return false;
      const blob = [e.id, e.getAttribute('title'), e.getAttribute('aria-label'), e.getAttribute('data-act'), e.className].join(' ');
      return /gear|setting|إعدادات/i.test(blob) && !/gearBody|gearTabs|gearX/.test(e.id || '');
    });
    if (!cands.length) return 'no-candidate';
    cands[0].click();
    return 'clicked:' + (cands[0].id || cands[0].className).slice(0, 40);
  })()`);
  log('open settings:', opened);
  await sleep(1500);
  await shotNow('panel-assistant');

  const tabs = await evalJs("var t=document.getElementById('gearTabs'); t ? t.innerText : ''");
  log('settings tabs:', JSON.stringify(tabs));

  // switch to the updates tab
  const switched = await evalJs(`(() => {
    const t = document.getElementById('gearTabs');
    if (!t) return 'no-tabs';
    const b = [...t.querySelectorAll('button')].find(x => /تحديثات/.test(x.innerText));
    if (!b) return 'no-update-tab';
    b.click();
    return 'clicked-update-tab';
  })()`);
  log('switch to updates tab:', switched);

  let upText = '';
  for (let i = 0; i < 40; i++) {
    await sleep(1000);
    upText = (await evalJs("var e=document.getElementById('upOut'); e ? e.textContent : ''")) || '';
    if (upText && !/بفحص/.test(upText)) break;
  }
  writeFileSync(`${outDir}/update-check-panel.txt`, upText);
  log('update check says:', upText);
  const bodyText = (await evalJs("var b=document.getElementById('gearBody'); b ? b.innerText : ''")) || '';
  writeFileSync(`${outDir}/panel-text.txt`, bodyText);
  await shotNow('panel-update');

  ws.close();
  process.exit(0);
} catch (e) {
  log('failed:', e.message);
  process.exit(0);
}
