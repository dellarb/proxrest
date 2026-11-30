// Capture native PVE GUI evidence for the restic storage (Playwright, headless).
// usage: PVE_URL=https://host:8006 PVE_PASS=... node capture.js <storage> <outdir>
const pw = require(process.env.PW_CORE || 'playwright-core');
const [storage, outdir] = process.argv.slice(2);
(async () => {
  const browser = await pw.chromium.launch({ executablePath: process.env.CHROME });
  const ctx = await browser.newContext({ ignoreHTTPSErrors: true, viewport: { width: 1500, height: 900 } });
  const page = await ctx.newPage();
  await page.goto(process.env.PVE_URL);
  await page.locator('input[name=username]').fill('root');
  await page.locator('input[name=password]').fill(process.env.PVE_PASS);
  await page.keyboard.press('Enter');
  await page.waitForTimeout(4000);
  const ok = page.getByRole('button', { name: 'OK' });
  if (await ok.count()) await ok.first().click().catch(() => {});
  await page.waitForTimeout(500);
  await page.goto(`${process.env.PVE_URL}/#v1:0:=storage%2Fpve-dev%2F${storage}:4:::::::`);
  await page.waitForTimeout(3000);
  await page.getByText('Backups', { exact: true }).first().click();
  await page.waitForTimeout(6000);
  await page.screenshot({ path: `${outdir}/gui-${storage}-backups.png` });
  // select first VM backup row and open the native restore dialog
  await page.locator('.x-grid-row').filter({ hasText: 'qemu/9901' }).first().click();
  await page.getByRole('button', { name: 'Restore' }).first().click();
  await page.waitForTimeout(3000);
  await page.screenshot({ path: `${outdir}/gui-${storage}-restore-dialog.png` });
  if (process.env.GUI_RESTORE_VMID) {
    const vmid = page.locator('.x-window input[name=vmid]');
    await vmid.fill(process.env.GUI_RESTORE_VMID);
    await page.locator('.x-window').getByRole('button', { name: 'Restore' }).click();
    await page.waitForTimeout(2000);
    const yes = page.getByRole('button', { name: 'Yes' });
    if (await yes.count()) await yes.first().click();
    await page.waitForTimeout(45000);
    await page.screenshot({ path: `${outdir}/gui-${storage}-restore-task.png` });
    await page.keyboard.press('Escape');
  }
  await page.keyboard.press('Escape');
  await page.waitForTimeout(500);
  // show configuration (archive_get_guest_config through the provider)
  const sc = page.getByRole('button', { name: 'Show Configuration' });
  if (await sc.count()) { await sc.first().click(); await page.waitForTimeout(4000);
    await page.screenshot({ path: `${outdir}/gui-${storage}-show-config.png` }); await page.keyboard.press('Escape'); }
  await browser.close();
})().catch(e => { console.error(e); process.exit(1); });
