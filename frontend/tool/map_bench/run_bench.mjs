// Drives the release-web map benchmark (tool/map_bench/main.dart) in real
// Chrome over the DevTools protocol. Dev-only; nothing here ships.
//
//   flutter build web --release -t tool/map_bench/main.dart -o build/map_bench
//   mkdir build/map_bench/bench   # then save GET /api/v1/services/<id>/ as
//                                 # build/map_bench/bench/<name>.json
//   cd tool/map_bench && npm i --no-save puppeteer-core
//   node run_bench.mjs ../../build/map_bench mobile "svc=<name>&n=50&seq=idle:5,pan:5,zoom:5,one:5,burst:5" label
//
// Profiles: desktop (1366x800, DPR 1) or mobile (390x844, DPR 3, 4x CPU
// throttle; the GPU is not throttled). Prints one JSON line with per-phase
// frame intervals, FrameTiming build/raster, map rebuilds, CPU time and OSM
// tile requests. Env: BLOCK_TILES=1 blocks tile.openstreetmap.org,
// SHOT=file.png saves a screenshot at the end, HEADED=1 shows the window.
// Uses the Chrome install at the path below; adjust for your machine.
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import puppeteer from 'puppeteer-core';

const [, , buildDir, profile = 'desktop', query = 'svc=ktira&n=0', label = ''] = process.argv;
const types = { '.html': 'text/html', '.js': 'text/javascript', '.mjs': 'text/javascript', '.wasm': 'application/wasm', '.json': 'application/json', '.png': 'image/png', '.otf': 'font/otf', '.ttf': 'font/ttf' };
const server = http.createServer((req, res) => {
  let p = decodeURIComponent(new URL(req.url, 'http://x').pathname);
  if (p === '/') p = '/index.html';
  const f = path.join(buildDir, p);
  if (!fs.existsSync(f) || fs.statSync(f).isDirectory()) { res.writeHead(404); return res.end(); }
  res.writeHead(200, { 'Content-Type': types[path.extname(f)] || 'application/octet-stream' });
  fs.createReadStream(f).pipe(res);
}).listen(0);
const port = server.address().port;

const userDataDir = fs.mkdtempSync(path.join(process.env.TEMP || '.', 'mb-'));
const browser = await puppeteer.launch({
  executablePath: 'C:/Program Files/Google/Chrome/Application/chrome.exe',
  headless: process.env.HEADED ? false : 'new',
  userDataDir,
  args: ['--window-size=1400,1000', '--ignore-gpu-blocklist', '--enable-gpu-rasterization', '--disable-renderer-backgrounding', '--disable-background-timer-throttling', '--disable-backgrounding-occluded-windows'],
  defaultViewport: null,
});
const page = await browser.newPage();
const cdp = await page.createCDPSession();
await cdp.send('Performance.enable');
if (process.env.BLOCK_TILES) { await cdp.send('Network.enable'); await cdp.send('Network.setBlockedURLs', { urls: ['*tile.openstreetmap.org*'] }); }
if (profile === 'mobile') {
  await page.emulate({ viewport: { width: 390, height: 844, deviceScaleFactor: 3, isMobile: true, hasTouch: true }, userAgent: 'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0 Mobile Safari/537.36' });
  await cdp.send('Emulation.setCPUThrottlingRate', { rate: 4 });
} else {
  await page.setViewport({ width: 1366, height: 800, deviceScaleFactor: 1 });
}

let phase = 'startup';
const tiles = {};
const bump = (k, f) => { tiles[phase] ??= { requests: 0, fromCache: 0, bytes: 0 }; tiles[phase][k] += f; };
page.on('request', (r) => { if (r.url().includes('tile.openstreetmap.org')) bump('requests', 1); });
page.on('requestfinished', (r) => { if (!r.url().includes('tile.openstreetmap.org')) return; const resp = r.response(); if (resp?.fromCache()) bump('fromCache', 1); });

const metrics = async () => Object.fromEntries((await cdp.send('Performance.getMetrics')).metrics.map((m) => [m.name, m.value]));
let before = null;
const results = [];
let firstFrame = null;
let resolveDone; const expected = (new URLSearchParams(query).get("seq") || "idle:5,pan:6,zoom:6").split(",").length;
const done = new Promise((resolve) => { resolveDone = resolve;
  page.on('console', async (msg) => {
    const t = msg.text(); if (t.startsWith('BENCH')) lg(t.slice(0, 40));
    if (t.startsWith('BENCH_FIRST_FRAME')) firstFrame = JSON.parse(t.slice(18));
    else if (t.startsWith('BENCH_PHASE_START')) { phase = t.split(' ')[1]; before = await metrics(); }
    else if (t.startsWith('BENCH ')) {
      const r = JSON.parse(t.slice(6));
      const after = await metrics();
      const d = (k) => +(after[k] - before[k]).toFixed(3);
      r.cpu = { taskSec: d('TaskDuration'), scriptSec: d('ScriptDuration'), layoutSec: d('LayoutDuration'), cpuPct: Math.round((100 * d('TaskDuration')) / r.seconds), heapMB: +(after.JSHeapUsedSize / 1e6).toFixed(1) };
      r.tiles = tiles[r.phase] ?? { requests: 0, fromCache: 0 };
      results.push(r); if (results.length === expected) resolveDone();
      phase = 'between';
    } else if (t === 'BENCH_DONE') resolve();
    else if (/error|exception/i.test(t)) console.error('PAGE:', t.slice(0, 300));
  });
});
const t0 = Date.now(); const lg = (m) => process.stderr.write('[' + ((Date.now() - t0) / 1000).toFixed(1) + 's] ' + m + '\n');
lg('goto'); await page.goto(`http://localhost:${port}/?${query}`); lg('loaded');
const gpu = await page.evaluate(() => { const g = document.createElement('canvas').getContext('webgl2'); const e = g?.getExtension('WEBGL_debug_renderer_info'); return e ? g.getParameter(e.UNMASKED_RENDERER_WEBGL) : 'n/a'; });
lg('waiting'); await Promise.race([done, new Promise((r) => setTimeout(r, 400000))]);
if (process.env.SHOT) { await new Promise((r) => setTimeout(r, 2500)); await page.screenshot({ path: process.env.SHOT }); }
console.log(JSON.stringify({ label, profile, query, gpu, firstFrame, startupTiles: tiles.startup, results }));
lg('closing'); await browser.close(); lg('closed');
server.closeAllConnections(); server.close();
fs.rmSync(userDataDir, { recursive: true, force: true });
process.exit(0);
