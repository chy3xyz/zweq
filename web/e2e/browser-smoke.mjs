#!/usr/bin/env node
// 浏览器级 e2e 冒烟：真后端 + rsbuild dev + Playwright chromium。
// 覆盖：登录 → 侧栏「应用管理」→ /apps 渲染 → 注册 App 弹窗 → 无 pageerror。
// 用法: cd web && npm run e2e:browser
//   需要 zig-out/bin/zweq、zweq-admin（脚本默认会先 zig build；跳过设 ZWEQ_BROWSER_E2E_SKIP_BUILD=1）。
//   CI: playwright-core 已装时先 `npx playwright-core install chromium`；本地可用
//   ZWEQ_CHROMIUM_EXECUTABLE 指向已有 chromium 可执行文件。

import { spawn, spawnSync } from 'node:child_process';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { chromium } from 'playwright-core';

const WEB_DIR = fileURLToPath(new URL('..', import.meta.url));
const ROOT = path.resolve(WEB_DIR, '..');
const API_PORT = Number(process.env.ZWEQ_BROWSER_E2E_API_PORT ?? 8000);
const WEB_PORT = Number(process.env.ZWEQ_BROWSER_E2E_WEB_PORT ?? 3001);
const EMAIL = process.env.ZWEQ_BROWSER_E2E_EMAIL ?? 'browser@e2e.test';
const PASSWORD = process.env.ZWEQ_BROWSER_E2E_PASSWORD ?? 'BrowserE2e123!';
const BASE = 'http://localhost:' + WEB_PORT;

let failed = 0;
function check(ok, msg) {
  if (ok) console.log('  PASS  ' + msg);
  else {
    failed++;
    console.log('  FAIL  ' + msg);
  }
}

const kids = [];
function cleanupKids() {
  for (const k of kids) {
    try {
      k.kill('SIGTERM');
    } catch {}
  }
}

async function waitForUrl(url, timeoutMs = 30000) {
  const end = Date.now() + timeoutMs;
  let lastErr = '';
  while (Date.now() < end) {
    try {
      const r = await fetch(url);
      if (r.status < 500) return;
      lastErr = 'status ' + r.status;
    } catch (err) {
      lastErr = String(err);
    }
    await new Promise((res) => setTimeout(res, 250));
  }
  throw new Error('timeout waiting for ' + url + ' (' + lastErr + ')');
}

async function stopChild(child) {
  if (child.exitCode !== null) return;
  child.kill('SIGTERM');
  await new Promise((res) => {
    const t = setTimeout(() => {
      try {
        child.kill('SIGKILL');
      } catch {}
      res();
    }, 5000);
    child.once('exit', () => {
      clearTimeout(t);
      res();
    });
  });
}

const tmp = mkdtempSync(path.join(tmpdir(), 'zweq-browser-e2e-'));
const db = path.join(tmp, 'browser.db');
let browser;

try {
  if (!process.env.ZWEQ_BROWSER_E2E_SKIP_BUILD) {
    console.log('== zig build ==');
    const r = spawnSync('zig', ['build'], { cwd: ROOT, stdio: 'inherit' });
    if (r.status !== 0) throw new Error('zig build failed');
  }

  console.log('== boot fresh db (schema migrate) ==');
  const boot = spawn(path.join(ROOT, 'zig-out/bin/zweq'), [], {
    cwd: ROOT,
    env: { ...process.env, ZWEQ_SQLITE_PATH: db, ZWEQ_HTTP_PORT: String(API_PORT) },
    stdio: 'ignore',
  });
  kids.push(boot);
  await waitForUrl('http://127.0.0.1:' + API_PORT + '/health/live', 30000);
  await stopChild(boot);

  console.log('== create admin ==');
  const adm = spawnSync(
    path.join(ROOT, 'zig-out/bin/zweq-admin'),
    ['create-admin', '--email', EMAIL, '--password', PASSWORD, '--name', 'Browser E2E'],
    { cwd: ROOT, env: { ...process.env, ZWEQ_SQLITE_PATH: db }, stdio: 'inherit' },
  );
  if (adm.status !== 0) throw new Error('create-admin failed');

  console.log('== start backend + web dev server ==');
  const srv = spawn(path.join(ROOT, 'zig-out/bin/zweq'), [], {
    cwd: ROOT,
    env: { ...process.env, ZWEQ_SQLITE_PATH: db, ZWEQ_HTTP_PORT: String(API_PORT) },
    stdio: 'ignore',
  });
  kids.push(srv);
  await waitForUrl('http://127.0.0.1:' + API_PORT + '/health/live', 30000);

  const web = spawn('npm', ['run', 'dev'], {
    cwd: WEB_DIR,
    env: { ...process.env, ZWEQ_API_PROXY: 'http://127.0.0.1:' + API_PORT, ZWEQ_WEB_PORT: String(WEB_PORT) },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  kids.push(web);
  web.stderr.on('data', (d) => process.stderr.write(d));
  await waitForUrl(BASE + '/', 90000);

  console.log('== playwright: login → apps ==');
  browser = await chromium.launch({
    headless: true,
    executablePath: process.env.ZWEQ_CHROMIUM_EXECUTABLE || undefined,
  });
  const page = await browser.newPage({ viewport: { width: 1440, height: 900 } });
  const pageErrors = [];
  page.on('pageerror', (e) => pageErrors.push(String(e)));

  await page.goto(BASE + '/signin', { waitUntil: 'domcontentloaded' });
  await page.locator('input[type="email"]').fill(EMAIL);
  await page.locator('input[type="password"]').fill(PASSWORD);
  await page.getByRole('button', { name: '登录', exact: true }).click();
  await page.waitForURL((u) => !u.pathname.includes('/signin'), { timeout: 15000 });
  check(true, '登录成功并跳转');

  if (process.env.ZWEQ_BROWSER_E2E_DEBUG) {
    await page.waitForTimeout(2000);
    console.log('DEBUG url:', page.url());
    console.log('DEBUG nav:', await page.locator('nav').innerText().catch((e) => String(e)));
    console.log('DEBUG body:', (await page.locator('body').innerText().catch(() => '')).slice(0, 800));
  }
  await page.waitForSelector('nav a[href="/apps"]', { timeout: 15000 });
  check(true, '侧栏出现「应用管理」');
  await page.locator('nav a[href="/apps"]').click();
  await page.waitForURL('**/apps', { timeout: 10000 });
  await page.waitForSelector('h2:has-text("应用（热插拔 App）")', { timeout: 10000 });
  check(true, '/apps 渲染标题');
  check((await page.getByText('App 包（zip：').count()) > 0, 'zip 安装入口可见');

  await page.getByRole('button', { name: '注册 App' }).click();
  await page.waitForSelector('text=manifest（JSON：menus / settings / server / webview_url）', { timeout: 5000 });
  check(true, '注册 App 弹窗可见');
  await page.keyboard.press('Escape');

  check(pageErrors.length === 0, '页面无 pageerror' + (pageErrors.length ? ': ' + pageErrors.join(' | ') : ''));
} catch (err) {
  failed++;
  console.log('  FAIL  ' + (err && err.stack ? err.stack : String(err)));
} finally {
  try {
    await browser?.close();
  } catch {}
  cleanupKids();
  await new Promise((res) => setTimeout(res, 500));
  try {
    rmSync(tmp, { recursive: true, force: true });
  } catch {}
}

console.log(failed === 0 ? 'BROWSER E2E OK' : 'BROWSER E2E FAILED (' + failed + ')');
process.exit(failed === 0 ? 0 : 1);
