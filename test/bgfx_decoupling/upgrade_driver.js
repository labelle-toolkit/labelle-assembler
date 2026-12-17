// assembler#997: save written by the previous release survives the upgrade
// on the same origin and app_id, and a new write survives a reload.
// usage: node upgrade_driver.js <old web dir> <old marker> <new web dir> <new marker> [<threaded new web dir>]
// Needs playwright-core and a Chromium it can launch (NODE_PATH may point at it).
// Prints PASS/FAIL lines; exit status 1 on any FAIL.
const { chromium } = require('playwright-core');
const http = require('http'), fs = require('fs'), path = require('path'), os = require('os');

const [oldDir, oldMarker, newDir, newMarker, threadedDir] = process.argv.slice(2);
let served = oldDir;
const types = { '.html': 'text/html', '.js': 'text/javascript', '.wasm': 'application/wasm' };
const server = http.createServer((req, res) => {
  const file = path.join(served, decodeURIComponent(req.url.split('?')[0]).replace(/^\/$/, '/game.html'));
  fs.readFile(file, (err, data) => {
    if (err) { res.writeHead(404); return res.end(); }
    res.writeHead(200, { 'Content-Type': types[path.extname(file)] || 'application/octet-stream', 'Cache-Control': 'no-store',
      // Cross-origin isolation, so the threaded build gets SharedArrayBuffer.
      'Cross-Origin-Opener-Policy': 'same-origin', 'Cross-Origin-Embedder-Policy': 'require-corp' });
    res.end(data);
  });
});

async function run(context, label, { blockIndexedDB = false } = {}) {
  const page = await context.newPage();
  if (blockIndexedDB) await page.addInitScript(() => { Object.defineProperty(window, 'indexedDB', { get() { throw new Error('blocked'); } }); });
  const lines = [];
  page.on('console', m => { const t = m.text(); if (t.includes('LABELLE997 ')) lines.push(t.slice(t.indexOf('LABELLE997 ') + 11)); });
  page.on('pageerror', e => lines.push('pageerror=' + e.message));
  await page.goto(`http://127.0.0.1:${server.address().port}/game.html`);
  const deadline = Date.now() + 60000;
  while (Date.now() < deadline && !lines.some(l => l.startsWith('wrote=') || l.startsWith('error=') || l.startsWith('pageerror='))) await page.waitForTimeout(250);
  await page.close();
  console.log(`${label}: ${lines.join(' | ') || '(no probe output)'}`);
  return lines;
}

(async () => {
  await new Promise(r => server.listen(0, '127.0.0.1', r));
  const profile = fs.mkdtempSync(path.join(os.tmpdir(), 'a997-'));
  const args = ['--use-angle=swiftshader', '--enable-unsafe-swiftshader', '--autoplay-policy=no-user-gesture-required'];
  let ctx = await chromium.launchPersistentContext(profile, { headless: true, args });
  const expect = (lines, want, what) => { if (!lines.includes(want)) { console.log(`FAIL ${what}: expected "${want}"`); process.exitCode = 1; } else console.log(`PASS ${what}`); };

  const a = await run(ctx, 'old build, first run');
  expect(a, 'read=<none>', 'old build starts with no save');
  expect(a, 'wrote=' + oldMarker, 'old build writes its save');
  await ctx.close();

  served = newDir; // upgrade in place: same origin, same app_id, browser restarted
  ctx = await chromium.launchPersistentContext(profile, { headless: true, args });
  const b = await run(ctx, 'new build after upgrade');
  expect(b, 'read=' + oldMarker, 'new build reads the save the old release wrote');
  expect(b, 'wrote=' + newMarker, 'new build writes');
  const c = await run(ctx, 'new build after reload');
  expect(c, 'read=' + newMarker, 'new write survives a reload');
  await ctx.close();

  served = oldDir; // rollback: the previous release reads what the new one wrote
  ctx = await chromium.launchPersistentContext(profile, { headless: true, args });
  const r = await run(ctx, 'old build after rollback');
  expect(r, 'read=' + newMarker, 'rollback: the previous release reads the new save');
  await ctx.close();

  served = newDir; // the migrated provider, not the bundled bridge, must handle it
  ctx = await chromium.launchPersistentContext(fs.mkdtempSync(path.join(os.tmpdir(), 'a997-')), { headless: true, args });
  const d = await run(ctx, 'new build, IndexedDB unavailable', { blockIndexedDB: true });
  if (d.some(l => l.startsWith('error=')) && !d.some(l => l.startsWith('wrote='))) console.log('PASS IndexedDB unavailable reports a storage error, no false save');
  else { console.log('FAIL IndexedDB unavailable handling'); process.exitCode = 1; }
  await ctx.close();

  if (threadedDir) {
    served = threadedDir;
    ctx = await chromium.launchPersistentContext(fs.mkdtempSync(path.join(os.tmpdir(), 'a997-')), { headless: true, args });
    const t = await run(ctx, 'threaded new build');
    expect(t, 'read=<none>', 'threaded build starts');
    expect(t, 'wrote=' + newMarker, 'threaded build writes');
    const u = await run(ctx, 'threaded new build after reload');
    expect(u, 'read=' + newMarker, 'threaded write survives a reload');
    await ctx.close();
  }
  server.close();
})();
