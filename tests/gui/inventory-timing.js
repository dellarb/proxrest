// Measure the native Backups view of a restic storage in a real browser (Playwright, headless).
// usage: PVE_URL=https://host:8006 PVE_PASS=... [NODE=pve-dev] [SCREENSHOTS=dir] node inventory-timing.js <storage> [expected-rows]
// Prints one JSON line: API response time of the storage content request, time until the grid is
// populated, and the time of a search and a sort over the loaded rows.
const assert = require('node:assert/strict');
const { chromium } = require(process.env.PW_CORE || 'playwright-core');
const { PVE_URL, PVE_PASS, SCREENSHOTS } = process.env;
const NODE = process.env.NODE || 'pve-dev';
const [storage, expected] = process.argv.slice(2);
assert.ok(PVE_URL && PVE_PASS && storage);

(async () => {
  const browser = await chromium.launch({ executablePath: process.env.CHROME });
  const ctx = await browser.newContext({ ignoreHTTPSErrors: true, viewport: { width: 1500, height: 900 } });
  const page = await ctx.newPage();
  const result = { storage, expected_rows: expected ? Number(expected) : null };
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
    await page.goto(`${PVE_URL}/#v1:0:=storage%2F${NODE}%2F${storage}:4:::::::`);
    let apiStart = null;
    page.on('request', r => { if (r.url().includes(`/storage/${storage}/content`) && apiStart === null) apiStart = Date.now(); });
    const waitMs = Number(process.env.WAIT_MS || 600000);
    const api = page.waitForResponse(r => r.url().includes(`/storage/${storage}/content`), { timeout: waitMs });
    // a request the browser gives up on (ExtJS aborts after its own timeout) never produces a response
    const aborted = new Promise(res => page.on('requestfailed', r => {
      if (r.url().includes(`/storage/${storage}/content`)) res({ failed: r.failure() && r.failure().errorText });
    }));
    const clickAt = Date.now();
    await page.getByText('Backups', { exact: true }).first().click();
    const first = await Promise.race([api, aborted]);
    if (first && first.failed !== undefined) {
      result.api_aborted_after_ms = Date.now() - clickAt;
      result.api_abort_reason = first.failed;
      throw new Error('the browser abandoned the listing request');
    }
    const resp = first;
    result.api_status = resp.status();
    result.api_ms = Date.now() - (apiStart ?? clickAt);
    const rows = page.locator('.x-grid-row');
    await rows.first().waitFor({ timeout: 600000 }).catch(() => {});
    result.first_row_ms = Date.now() - clickAt;
    const body = await resp.json().catch(() => null);
    result.api_rows = body && body.data ? body.data.length : null;
    if (SCREENSHOTS) await page.screenshot({ path: `${SCREENSHOTS}/gui-${storage}-backups-timing.png` });
    // responsiveness over the loaded rows: search, then sort by clicking the Date column
    const search = page.locator('input[name=search], input[placeholder*="Search"]').first();
    if (await search.count()) {
      const t = Date.now();
      await search.fill('qemu/98');
      await page.waitForTimeout(50);
      await page.locator('.x-grid-row').first().waitFor();
      result.search_ms = Date.now() - t;
    }
    const t2 = Date.now();
    await page.locator('.x-column-header').filter({ hasText: 'Date' }).first().click();
    await page.locator('.x-grid-row').first().waitFor();
    result.sort_ms = Date.now() - t2;
    result.ok = true;
  } catch (e) {
    result.ok = false;
    result.error = String(e).split('\n')[0];
  }
  console.log(JSON.stringify(result));
  await browser.close();
  process.exit(result.ok ? 0 : 1);
})();
