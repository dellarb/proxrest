// Run on a disposable Proxmox VE 9.3.1+ node with the package installed.
// Use a unique TEST_ID and remove its test storage entries and repository after the run.
const assert = require('node:assert/strict');
const { chromium } = require(process.env.PW_CORE || 'playwright-core');

const { PVE_URL, PVE_PASS, TEST_ID, TEST_MOUNT = '/mnt/restic-local', SCREENSHOTS,
  TEST_REST_URL, TEST_REST_USER, TEST_REST_PASSWORD, TEST_REPO_PASSWORD, TEST_NODE = 'pve-dev',
  FRESH_HOST = '' } = process.env;
assert.ok(PVE_URL && PVE_PASS);
assert.ok(FRESH_HOST ? TEST_ID === 'restic-dr' && TEST_REST_URL && TEST_NODE !== 'pve-dev'
  : /^restic-web-[a-z0-9]+$/.test(TEST_ID || ''));
const endpoint = path => new URL(path, PVE_URL).href;

async function main() {
  const browser = await chromium.launch({ executablePath: process.env.CHROME });
  const ctx = await browser.newContext({ ignoreHTTPSErrors: true, viewport: { width: 1440, height: 900 } });
  const page = await ctx.newPage();
  const notice = page.getByRole('button', { name: 'OK', exact: true });
  const wizard = page.locator('.x-window').filter({ has: page.getByRole('tab', { name: 'Type', exact: true }) });
  const field = name => wizard.locator('input[name="' + name + '"]');
  const button = name => wizard.getByRole('button', { name, exact: true });
  const storage = id => ctx.request.get(endpoint('/api2/json/storage/' + id));

  async function openRestic() {
    await page.getByRole('button', { name: 'Add', exact: true }).click();
    await wizard.getByText('ProxRest- Backup to Restic', { exact: true }).click();
    await button('Next').click();
    await field('restic-repo').waitFor();
  }

  async function submit(error) {
    await button('Next').click();
    // Proxmox suppresses Add for 500 ms after a wizard tab change.
    await page.waitForTimeout(550);
    const [response] = await Promise.all([
      page.waitForResponse(r => new URL(r.url()).pathname === '/api2/extjs/storage' && r.request().method() === 'POST'),
      button('Add').click(),
    ]);
    const result = await response.json();
    assert.equal(Boolean(result.success), !error);
    if (error) {
      await page.getByText(error, { exact: false }).last().waitFor();
      await notice.click();
    } else {
      await wizard.waitFor({ state: 'hidden' });
    }
  }

  try {
    await page.goto(endpoint('/'));
    await page.locator('input[name=username]').fill('root');
    await page.locator('input[name=password]').fill(PVE_PASS);
    await Promise.all([
      page.waitForResponse(r => r.url().endsWith('/access/ticket') && r.request().method() === 'POST' && r.ok()),
      page.keyboard.press('Enter'),
    ]);
    await notice.first().click({ timeout: 5000 }).catch(() => {});
    await page.getByText('Datacenter', { exact: true }).first().click();
    await page.getByText('Storage', { exact: true }).first().click();

    if (!FRESH_HOST) {
      await openRestic();
      assert.equal(await field('restic-password').getAttribute('type'), 'password');
      assert.equal(await field('password').getAttribute('type'), 'password');
      await wizard.getByText(/^Repository password/).waitFor();
      await wizard.getByText(/^HTTP username/).waitFor();
      await wizard.getByText(/^HTTP password/).waitFor();
      assert.equal(await field('restic-setup').count(), 0);
      assert.equal(await field('restic-local-binding').count(), 0);
      assert.equal(await field('namespace').getAttribute('placeholder'), TEST_NODE);
      if (SCREENSHOTS) await page.screenshot({ path: SCREENSHOTS + '/restic-native-add.png' });

      const password = 'disposable-browser-test-password';
      const repo = TEST_MOUNT + '/' + TEST_ID;
      await field('storage').fill(TEST_ID);
      await field('restic-repo').fill(repo);
      await field('restic-password').fill(password);
      await submit();
      const response = await storage(TEST_ID);
      assert.ok(response.ok());
      const config = (await response.json()).data;
      assert.equal(config['restic-repo'], repo);
      assert.equal(config['restic-password'], undefined);
      assert.equal(config.namespace, TEST_NODE);
      assert.equal(config.is_mountpoint, undefined);
      assert.equal(JSON.parse(config['restic-local-binding'])[0], TEST_MOUNT);

      await openRestic();
      await field('storage').fill(TEST_ID + '-attach');
      await field('restic-repo').fill(repo);
      await field('restic-password').fill('wrong-password');
      await submit('The Restic repository password is incorrect');
      assert.equal((await storage(TEST_ID + '-attach')).ok(), false);
      await field('restic-password').fill(password);
      await submit();
      const attached = await storage(TEST_ID + '-attach');
      assert.ok(attached.ok());
      assert.equal((await attached.json()).data['restic-local-binding'], config['restic-local-binding']);

      await openRestic();
      await field('storage').fill(TEST_ID + '-nonempty');
      await field('restic-repo').fill(repo + '/keys');
      await field('restic-password').fill(password);
      await submit('Check that the destination is empty and writable');
      assert.equal((await storage(TEST_ID + '-nonempty')).ok(), false);
      await wizard.locator('.x-tool-close').click();

      await openRestic();
      await field('storage').fill(TEST_ID + '-root');
      await field('restic-repo').fill('/var/lib/' + TEST_ID);
      await field('restic-password').fill(password);
      const pathTip = wizard.locator('[data-qtip*="root filesystem shares space"]');
      await pathTip.hover();
      await page.getByText(/root filesystem shares space/).last().waitFor();
      await submit();
      const root = (await (await storage(TEST_ID + '-root')).json()).data;
      assert.equal(JSON.parse(root['restic-local-binding'])[0], '/');
    }

    if (TEST_REST_URL) {
      await openRestic();
      const id = FRESH_HOST ? TEST_ID : TEST_ID + '-rest';
      await field('storage').fill(id);
      await field('restic-repo').fill(TEST_REST_URL);
      await field('restic-password').fill(TEST_REPO_PASSWORD);
      await field('username').fill(TEST_REST_USER);
      await field('password').fill(TEST_REST_PASSWORD);
      await wizard.getByText('Append-only server', { exact: false }).click();
      await submit();

      const rest = await storage(id);
      assert.ok(rest.ok());
      const saved = (await rest.json()).data;
      assert.equal(saved['restic-append-only'], 1);
      assert.equal(saved['restic-repo'], 'rest:' + TEST_REST_URL);
      assert.equal(saved.password, undefined);
      assert.equal(saved['restic-password'], undefined);
      if (FRESH_HOST) assert.equal(saved.namespace, TEST_NODE);

      await page.reload();
      const node = page.locator('.x-tree-node-text').filter({ hasText: new RegExp('^' + TEST_NODE + '$') });
      const resource = page.locator('.x-tree-node-text').filter({ hasText: id + ' (' + TEST_NODE + ')' });
      const nodeRow = node.locator('xpath=ancestor::tr');
      if (await nodeRow.getAttribute('aria-expanded') === 'false') {
        await nodeRow.locator('.x-tree-expander').click();
      }
      await resource.click();
      await page.getByText('Backups', { exact: true }).first().click();
      const row = page.locator('.x-grid-row');
      const vm = row.filter({ hasText: FRESH_HOST ? '06d18b99-776f-4728-90c3-e3f52227ee1f' : /qemu\/\d+\// }).first();
      if (FRESH_HOST) {
        await vm.waitFor({ timeout: 120000 });
        await row.filter({ hasText: '95564c28-925d-4cd1-b0db-972aa37acd98' }).first().waitFor({ timeout: 120000 });
        if (SCREENSHOTS) await page.screenshot({ path: SCREENSHOTS + '/fresh-host-native-backups.png' });
      }
      await vm.click();
      await page.getByRole('button', { name: 'Restore', exact: true }).click();
      await page.locator('.x-window input[name=vmid]').waitFor();
    }

    assert.equal((await ctx.request.get(endpoint('/pve-docs/pve-restic.html'))).ok(), false);
    if (FRESH_HOST) {
      console.log('PASS native UI attached the repository, showed both historical recovery points and opened restore');
      return;
    }
    console.log('PASS native Proxmox storage setup, dedicated mount and root initialization, attach, connection errors, and credential privacy' +
      (TEST_REST_URL ? ', authenticated REST attachment, backup inventory and restore dialog' : ''));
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
