// Run against a disposable PVE host with the package installed and a mounted test filesystem.
// Use a unique TEST_ID and remove its test storage entries and repository after the run.
const assert = require('node:assert/strict');
const { chromium } = require(process.env.PW_CORE || 'playwright-core');

const { PVE_URL, PVE_PASS, TEST_ID, TEST_MOUNT = '/mnt/restic-local', SCREENSHOTS } = process.env;
assert.ok(PVE_URL && PVE_PASS && /^restic-web-[a-z0-9]+$/.test(TEST_ID || ''));
const setup = new URL('/pve-docs/pve-restic.html', PVE_URL).href;

async function main() {
  const browser = await chromium.launch({ executablePath: process.env.CHROME });
  const ctx = await browser.newContext({ ignoreHTTPSErrors: true, viewport: { width: 1440, height: 900 } });
  const page = await ctx.newPage();
  try {
    await page.goto(setup);
    await page.getByRole('link', { name: 'Sign in to Proxmox' }).waitFor();
    assert.equal(await page.getByRole('button', { name: 'Check and add storage' }).isDisabled(), true);
    await page.getByRole('link', { name: 'Sign in to Proxmox' }).click();
    await page.locator('input[name=username]').fill('root');
    await page.locator('input[name=password]').fill(PVE_PASS);
    await Promise.all([
      page.waitForResponse(r => r.url().endsWith('/access/ticket') && r.request().method() === 'POST' && r.ok()),
      page.keyboard.press('Enter'),
    ]);
    await page.waitForFunction(() => document.cookie.includes('PVEAuthCookie='));
    await page.goto(setup);
    await page.getByRole('button', { name: 'Check and add storage' }).waitFor();
    assert.equal(await page.locator('input[name=repoPassword]').getAttribute('type'), 'password');
    if (SCREENSHOTS) {
      await page.screenshot({ path: SCREENSHOTS + '/restic-setup-desktop.png' });
      await page.setViewportSize({ width: 390, height: 844 });
      await page.emulateMedia({ colorScheme: 'dark' });
      await page.screenshot({ path: SCREENSHOTS + '/restic-setup-mobile.png', fullPage: true });
      assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
    }

    const password = 'disposable-browser-test-password';
    await page.getByLabel('Storage ID').fill(TEST_ID);
    await page.getByLabel('Repository type').selectOption('local');
    await page.getByLabel('Repository path').fill(TEST_MOUNT + '/' + TEST_ID);
    await page.getByLabel('Mount point on this node').fill(TEST_MOUNT);
    await page.getByLabel('Restic repository password').fill(password);
    async function submit(expected) {
      await page.getByRole('button', { name: 'Check and add storage' }).click();
      await page.getByRole('status').filter({ hasText: expected }).waitFor();
    }
    async function storage(id) {
      return ctx.request.get(new URL('/api2/json/storage/' + id, PVE_URL).href);
    }
    await submit('No repository was found');
    assert.equal((await storage(TEST_ID)).ok(), false);
    await page.getByText('Repository options', { exact: true }).click();
    await page.getByLabel('Initialize a new repository at this location').check();
    await submit('Storage added.');
    let response = await storage(TEST_ID);
    assert.ok(response.ok());
    let config = (await response.json()).data;
    assert.equal(config.type, 'restic');
    assert.equal(config['restic-password'], undefined);
    assert.equal(config['restic-setup'], undefined);

    await page.goto(setup);
    await page.getByLabel('Storage ID').fill(TEST_ID + '-attached');
    await page.getByLabel('Repository type').selectOption('local');
    await page.getByLabel('Repository path').fill(TEST_MOUNT + '/' + TEST_ID);
    await page.getByLabel('Mount point on this node').fill(TEST_MOUNT);
    await page.getByLabel('Restic repository password').fill('wrong-password');
    await submit('The Restic repository password is incorrect');
    assert.equal((await storage(TEST_ID + '-attached')).ok(), false);
    await page.getByLabel('Restic repository password').fill(password);
    await page.getByText('Repository options', { exact: true }).click();
    await page.getByLabel('Initialize a new repository at this location').check();
    await submit('A repository already exists here');
    assert.equal((await storage(TEST_ID + '-attached')).ok(), false);
    await page.getByLabel('Initialize a new repository at this location').uncheck();
    await submit('Storage added.');
    response = await storage(TEST_ID + '-attached');
    assert.ok(response.ok());
    assert.equal((await response.json()).data['restic-repo'], config['restic-repo']);

    const { TEST_REST_URL, TEST_REST_USER, TEST_REST_PASSWORD, TEST_REPO_PASSWORD,
      TEST_NODE = 'pve-dev' } = process.env;
    if (TEST_REST_URL) {
      await page.goto(setup);
      await page.getByLabel('Storage ID').fill(TEST_ID + '-rest');
      await page.getByLabel('Repository URL').fill(TEST_REST_URL);
      await page.getByLabel('Restic repository password').fill(TEST_REPO_PASSWORD);
      await page.getByLabel('REST username').fill(TEST_REST_USER);
      await page.getByLabel('REST password', { exact: true }).fill(TEST_REST_PASSWORD);
      await page.getByLabel('Server enforces append-only access').check();
      await submit('Storage added.');
      const rest = await storage(TEST_ID + '-rest');
      assert.ok(rest.ok());
      config = (await rest.json()).data;
      assert.equal(config['restic-append-only'], 1);
      assert.equal(config['restic-repo'], 'rest:' + TEST_REST_URL);
      assert.equal(config.password, undefined);

      const storagePath = TEST_NODE + '/storage/' + TEST_ID + '-rest';
      const content = await ctx.request.get(new URL('/api2/json/nodes/' + storagePath + '/content', PVE_URL).href);
      assert.ok(content.ok());
      const points = (await content.json()).data;
      assert.ok(points.some(point => point.volid.startsWith(TEST_ID + '-rest:backup/')));
      const treePath = encodeURIComponent('storage/' + TEST_NODE + '/' + TEST_ID + '-rest');
      await page.setViewportSize({ width: 1440, height: 900 });
      await page.goto(new URL('/#v1:0:=' + treePath + ':4:::::::', PVE_URL).href);
      const notice = page.getByRole('button', { name: 'OK', exact: true });
      await notice.first().click({ timeout: 5000 }).catch(() => {});
      await page.getByText('Backups', { exact: true }).first().click();
      await page.locator('.x-grid-row').filter({ hasText: /(?:qemu|lxc)\/\d+\// }).first().waitFor();
    }
    console.log('PASS Proxmox browser sign-in, local initialize and attach, connection errors, and credential privacy' +
      (TEST_REST_URL ? ', authenticated REST attach and native backup inventory' : ''));
  } finally {
    await browser.close();
  }
}

main().catch(error => {
  let output = error.stack || String(error);
  for (const secret of [PVE_PASS, process.env.TEST_REST_PASSWORD, process.env.TEST_REPO_PASSWORD]) {
    if (secret) output = output.replaceAll(secret, '[redacted]');
  }
  console.error(output);
  process.exitCode = 1;
});
