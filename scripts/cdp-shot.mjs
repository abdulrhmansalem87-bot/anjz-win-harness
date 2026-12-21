// Viewport-exact screenshots of the running ANJZ window via Electron's DevTools protocol.
// Used only as a second source: the primary shots come from the real Windows window.
import { mkdirSync, writeFileSync } from 'node:fs';

const port = process.argv[2] || '9222';
const outDir = process.argv[3] || 'out/shots';
const sizes = [[1440, 813], [1920, 1080], [1366, 768], [1280, 720]];
const log = (...a) => console.log('[cdp]', ...a);
const sleep = ms => new Promise(r => setTimeout(r, ms));

if (typeof WebSocket === 'undefined') {
  log('this node has no global WebSocket - skipping CDP capture');
  process.exit(0);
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
    const ws = new WebSocket(url);
    ws.addEventListener('open', () => res(ws));
    ws.addEventListener('error', () => rej(new Error('ws error ' + url)));
  });
}

try {
  mkdirSync(outDir, { recursive: true });
  let targets = [];
  for (let i = 0; i < 20; i++) {
    try {
      const r = await fetch(`http://127.0.0.1:${port}/json/list`);
      targets = await r.json();
      if (targets.some(t => t.type === 'page')) break;
    } catch (e) { log('devtools not listening yet:', e.message); }
    await sleep(2000);
  }
  const page = targets.find(t => t.type === 'page' && /index\.html/i.test(t.url || '')) || targets.find(t => t.type === 'page');
  if (!page) { log('no page target found; targets =', JSON.stringify(targets).slice(0, 400)); process.exit(0); }
  log('target:', page.url);
  const ws = await openWs(page.webSocketDebuggerUrl);
  const cdp = new Cdp(ws);
  await cdp.send('Page.enable');
  const info = await cdp.send('Runtime.evaluate', { expression: 'JSON.stringify({w: innerWidth, h: innerHeight, dpr: devicePixelRatio, ua: navigator.userAgent})', returnByValue: true });
  log('page says:', info.result && info.result.value);
  for (const [w, h] of sizes) {
    await cdp.send('Emulation.setDeviceMetricsOverride', { width: w, height: h, deviceScaleFactor: 1, mobile: false });
    await sleep(1500);
    const shot = await cdp.send('Page.captureScreenshot', { format: 'png', captureBeyondViewport: false });
    writeFileSync(`${outDir}/cdp-${w}x${h}.png`, Buffer.from(shot.data, 'base64'));
    log(`saved cdp-${w}x${h}.png`);
  }
  ws.close();
  process.exit(0);
} catch (e) {
  log('failed:', e.message);
  process.exit(0);
}
