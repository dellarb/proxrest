// Restore a recovery point through the native PVE web UI and wait for the restore task to finish.
// usage: PVE_URL=... PVE_PASS=... [NODE=pve-dev] [SCREENSHOTS=dir] node restore.js <storage> <qemu|lxc> <source-vmid> <new-vmid>
// Prints one JSON line with the task status. Run only against a disposable host and an isolated repository.
const assert = require('node:assert/strict');
const { chromium } = require(process.env.PW_CORE || 'playwright-core');
const { PVE_URL, PVE_PASS, SCREENSHOTS } = process.env;
const NODE = process.env.NODE || 'pve-dev';
const [storage, kind, source, target] = process.argv.slice(2);
assert.ok(PVE_URL && PVE_PASS && /^(qemu|lxc)$/.test(kind || '') && /^\d+$/.test(source || '') && /^99\d\d$/.test(target || ''));
const api = p => new URL('/api2/json' + p, PVE_URL).href;

(async () => {
  const browser = await chromium.launch({ executablePath: process.env.CHROME });
  const ctx = await browser.newContext({ ignoreHTTPSErrors: true, viewport: { width: 1500, height: 900 } });
  const page = await ctx.newPage();
  const result = { storage, kind, source, target };
  try {
    await page.goto(PVE_URL);
    await page.locator('input[name=username]').fill('root');
    await page.locator('input[name=password]').fill(PVE_PASS);
    await Promise.all([
      page.waitForResponse(r => r.url().endsWith('/access/ticket') && r.request().method() === 'POST' && r.ok()),
      page.keyboard.press('Enter'),
    ]);
    await page.getByRole('button', { name: 'OK', exact: true }).first().click({ timeout: 5000 }).catch(() => {});
    await page.waitForTimeout(1500);
    const before = ((await (await ctx.request.get(api(`/nodes/${NODE}/tasks?limit=50`))).json()).data || []).map(t => t.upid);
    await page.goto(`${PVE_URL}/#v1:0:=storage%2F${NODE}%2F${storage}:4:::::::`);
    await page.getByText('Backups', { exact: true }).first().click();
    const row = page.locator('.x-grid-row').filter({ hasText: `${kind}/${source}/` }).first();
    await row.waitFor({ timeout: 120000 });
    await row.click();
    await page.getByRole('button', { name: 'Restore', exact: true }).first().click();
    const win = page.locator('.x-window').filter({ has: page.locator('input[name=vmid]') });
    await win.locator('input[name=vmid]').fill(target);
    if (SCREENSHOTS) await page.screenshot({ path: `${SCREENSHOTS}/gui-restore-${kind}-dialog.png` });
    await win.getByRole('button', { name: 'Restore', exact: true }).click();
    await page.getByRole('button', { name: 'Yes', exact: true }).first().click({ timeout: 4000 }).catch(() => {});
    // the native task: find the new restore task and poll its status
    let task = null;
    for (let i = 0; i < 180 && !task; i++) {
      await page.waitForTimeout(2000);
      const list = (await (await ctx.request.get(api(`/nodes/${NODE}/tasks?limit=50`))).json()).data || [];
      task = list.find(t => !before.includes(t.upid) && /restore/.test(t.type) && String(t.id) === target) || null;
    }
    assert.ok(task, 'no restore task appeared');
    for (let i = 0; i < 300 && !task.endtime; i++) {
      await page.waitForTimeout(2000);
      const list = (await (await ctx.request.get(api(`/nodes/${NODE}/tasks?limit=50`))).json()).data || [];
      task = list.find(t => t.upid === task.upid) || task;
    }
    result.upid = task.upid;
    result.task_status = task.status;
    if (SCREENSHOTS) await page.screenshot({ path: `${SCREENSHOTS}/gui-restore-${kind}-task.png` });
    result.ok = task.status === 'OK';
  } catch (e) {
    result.ok = false;
    result.error = String(e).split('\n')[0];
    if (SCREENSHOTS) await page.screenshot({ path: `${SCREENSHOTS}/gui-restore-${kind}-error.png` }).catch(() => {});
  }
  console.log(JSON.stringify(result));
  await browser.close();
  process.exit(result.ok ? 0 : 1);
})();
