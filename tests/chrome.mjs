// No live profile or external site. Drive Chrome's actual toolbar action via
// the test-only pipe in this new headless Chrome for Testing instance.
import assert from 'node:assert/strict';
import { background, backgroundFill } from './background.mjs';
import { spawn, execFileSync } from 'node:child_process';
import { once } from 'node:events';
import { mkdtempSync, mkdirSync, writeFileSync, rmSync, unlinkSync, readFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve, dirname } from 'node:path';
import { createServer } from 'node:http';
import { createInterface } from 'node:readline';
import { chromium } from 'playwright-core';
import { setTimeout as wait } from 'node:timers/promises';

const windows = process.platform === 'win32';
if (windows && process.env.GITHUB_ACTIONS !== 'true' && process.env.AI_DESK_DISPOSABLE_VM !== '1')
  throw Error('Run Windows E2E on a disposable VM with AI_DESK_DISPOSABLE_VM=1.');
const mac = process.platform === 'darwin';
const app = process.env.AI_DESK_MAC_APP;
const temp = mkdtempSync(join(mac ? '/private/tmp' : tmpdir(), 'ai-desk-e2e-'));
const profile = join(temp, 'profile');
const env = {
  ...process.env,
  ...(windows ? { LOCALAPPDATA: join(temp, 'local') } : {}),
  HOME: temp,
  XDG_CONFIG_HOME: join(temp, '.config'),
};
let agent = resolve(process.env.AI_DESK_TEST_BIN || (windows ? '.work/agent.exe' : '.work/agent'));
const id = 'jamlnhhnilgcekpiahbcnobphlhajadc';
const host = 'local.aidesk.chrome';
let ext = resolve('extension');
let browser, cdp, page, worker, endpoint;
const clients = [];
const chromeTools = [
  'chrome_tabs',
  'chrome_read',
  'chrome_review',
  'chrome_fill',
  'chrome_click',
  'chrome_press',
  'chrome_scroll',
  'chrome_navigate',
  'chrome_wait',
  'chrome_open_tab',
  'chrome_undo',
  'chrome_release',
];
const deskTools = ['desk_status', 'desk_open', 'desk_read', 'desk_act', 'desk_pause', 'desk_close'];
const hudSelector = 'ai-desk-hud[data-aidesk-hud]';
const hudText = /AI 智能填表|AI 已暂停|AI 全权托管|切全权|结束交接|data-aidesk-hud/;
const secrets = /FAKE_PRIVATE|MASKED_DRAFT|sk-fixture-secret|4111111111111111|11010519491231002X/;

function control(result, label) {
  const item = result.controls.find((c) => c.label === label);
  assert(item, 'missing: ' + label);
  return item;
}
function ref(result, label) {
  const item = control(result, label);
  assert(item.ref, 'missing ref: ' + label);
  return item.ref;
}

async function until(test, why, timeout = 6000) {
  const deadline = Date.now() + timeout;
  do {
    const value = await test();
    if (value) return value;
    await wait(65);
  } while (Date.now() < deadline);
  throw Error('Timeout: ' + why);
}

async function client() {
  const child = spawn(app || agent, app ? ['--mcp', 'Codex', '--test-root', temp] : ['mcp'], {
    env,
    stdio: ['pipe', 'pipe', 'inherit'],
  });
  clients.push(child);
  const lines = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  let sequence = 0;
  async function rpc(method, params) {
    const id = ++sequence;
    child.stdin.write(JSON.stringify({ jsonrpc: '2.0', id, method, params }) + '\n');
    const { value, done } = await lines.next();
    assert(!done, 'stdio ended');
    const reply = JSON.parse(value);
    assert.equal(reply.id, id);
    assert(!reply.error, JSON.stringify(reply.error));
    return reply.result;
  }
  const init = await rpc('initialize', {
    protocolVersion: '2025-11-25',
    capabilities: {},
    clientInfo: { name: 'test', version: '1' },
  });
  assert.equal(init.serverInfo.name, app ? 'ai-desk' : 'ai-desk-chrome');
  child.stdin.write('{"jsonrpc":"2.0","method":"notifications/initialized"}\n');
  const names = (await rpc('tools/list', {})).tools.map((t) => t.name);
  assert.equal(names.length, app ? 18 : 12);
  assert.deepEqual(names.sort(), [...chromeTools, ...(app ? deskTools : [])].sort());
  return {
    async call(name, args = {}, ok = true) {
      const r = await rpc('tools/call', { name: 'chrome_' + name, arguments: args });
      assert.doesNotMatch(JSON.stringify(r), secrets, 'secret leaked in chrome_' + name);
      if (name === 'read' || name === 'review') assert.doesNotMatch(JSON.stringify(r), hudText);
      const obj = JSON.parse(r.content[0].text);
      assert.equal(r.isError, !ok, JSON.stringify(obj));
      assert.equal(obj.ok, ok);
      return obj;
    },
    async stop() {
      child.stdin.end();
      await once(child, 'exit');
    },
  };
}

async function action(target) {
  await target.bringToFront();
  const { targetInfos } = await cdp.send('Target.getTargets', { filter: [{ type: 'tab' }] });
  const t = targetInfos.find((t) => t.url === target.url() && t.embedderData?.tabActive);
  assert(t, 'expected active test tab');
  await cdp.send('Extensions.triggerAction', { id, targetId: t.targetId });
}

const html =
  '<!doctype html><meta charset="utf-8"><title>与其他页面同名</title>' +
  '<main><h1 id="auth"></h1><form><label>服务名称<input id="name" required maxlength="30"></label>' +
  '<label>服务内容<select id="category"><option value="">请选择</option><option value="nav">综合门户</option></select></label>' +
  '<label>备注<textarea id="notes"></textarea></label><label>后半段<input id="saved"></label>' +
  '<label>登录密码<input type="password" value="FAKE_PRIVATE"></label>' +
  '<input type="hidden" value="FAKE_PRIVATE"><label>验证码<input autocomplete="one-time-code" value="FAKE_PRIVATE"></label>' +
  '<div data-private>FAKE_PRIVATE<button>FAKE_PRIVATE</button></div>' +
  '<div class="tea-form__item"><div class="tea-form__label">项目简介</div><div><input id="sibling" placeholder="请填写"></div></div>' +
  '<div class="tea-form__item"><div class="tea-form__label">证件号码</div><input id="ignored" value="FAKE_PRIVATE"></div>' +
  '<div id="menu" class="tea-dropdown__header" aria-label="项目类型" aria-expanded="false">请选择</div>' +
  '<div class="list" hidden><div role="option">应用工具</div></div>' +
  '<label><input id="notify" type="checkbox">接收通知</label><label><input id="standard" type="radio">标准版</label>' +
  '<a href="/details">查看详情</a>' +
  '<button type="button" id="try">查看预览</button><button>提交</button></form></main>' +
  '<script>window.rev=Math.random();window.clicks=0;window.sent=0;window.events=0;' +
  'document.querySelector("#menu").onclick=e=>{e.currentTarget.setAttribute("aria-expanded","true");document.querySelector(".list").hidden=false};' +
  'document.querySelector("[role=option]").onclick=e=>{document.querySelector("#menu").textContent=e.currentTarget.textContent;document.querySelector(".list").hidden=true};' +
  'document.querySelector("form").onsubmit=e=>{e.preventDefault();sent++};' +
  'document.querySelector("#try").onclick=()=>clicks++;document.addEventListener("input",()=>events++);</script>';
const server = createServer((req, res) => {
  if (req.url === '/login') {
    res.writeHead(302, {
      'Set-Cookie': 'sample=fixture; HttpOnly; SameSite=Strict; Path=/',
      Location: '/form',
    });
    res.end();
    return;
  }
  const signed = req.headers.cookie === 'sample=fixture';
  res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-store' });
  if (req.url === '/frame') {
    res.end('<label>内嵌地址<input required id="address"></label><button type="button">内嵌预览</button>');
    return;
  }
  const marker = req.url === '/next' ? '下一页表单' : '原始表单';
  res.end(
    html.replace('<h1 id="auth"></h1>', '<h1>' + (signed ? '已登录' : '访客') + '</h1><p>' + marker + '</p>'),
  );
});
const testReg = 'HKCU\\Software\\Google\\Chrome\\NativeMessagingHosts\\' + host;
let createdRegistry = false;
async function start() {
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  endpoint = 'http://127.0.0.1:' + server.address().port;
  if (windows) {
    let exists = false;
    try {
      execFileSync('reg.exe', ['query', testReg], { stdio: 'ignore' });
      exists = true;
    } catch {}
    if (exists) throw Error('Refuse to overwrite existing Chrome configuration');
  }
  {
    const installed = execFileSync(agent, ['install'], { env, encoding: 'utf8' }).trim();
    createdRegistry = windows;
    const guide = readFileSync(installed, 'utf8');
    assert(guide.includes('codex mcp add') && !guide.includes('{{.Folder}}'));
    assert.equal(installed, execFileSync(agent, ['install'], { env, encoding: 'utf8' }).trim());
    assert(JSON.parse(execFileSync(agent, ['doctor'], { env })).registered);
    const pending = await client();
    assert.equal((await pending.call('tabs')).setup, 'extension_pending');
    await pending.stop();
    const registered = mac
      ? join(temp, 'Library/Application Support/Google/Chrome')
      : join(temp, '.config/google-chrome');
    const manifestFile = windows
      ? join(env.LOCALAPPDATA, 'AI Desk', 'Chrome', host + '.json')
      : join(registered, 'NativeMessagingHosts', host + '.json');
    const manifest = JSON.parse(readFileSync(manifestFile));
    agent = manifest.path;
    ext = join(dirname(dirname(agent)), 'extension');
    assert.equal(dirname(installed), dirname(agent));
    assert.deepEqual(manifest.allowed_origins, ['chrome-extension://' + id + '/']);
    for (const f of ['manifest.json', 'page.js', 'worker.js', 'dashboard.html', 'dashboard.js', 'desk.css']) {
      assert.deepEqual(
        readFileSync(join(ext, f)),
        readFileSync(join('extension', f)),
        'installed asset: ' + f,
      );
    }
    console.log('PASS  clean install, update check, registered payload');
  }
  const data = JSON.stringify({
    name: host,
    description: 'AI Desk fixture',
    path: agent,
    type: 'stdio',
    allowed_origins: ['chrome-extension://' + id + '/'],
  });
  for (const dir of [
    profile,
    join(temp, 'Library/Application Support/Google/ChromeForTesting'),
    join(temp, 'Library/Application Support/Google/Chrome'),
    join(temp, '.config/google-chrome-for-testing'),
  ]) {
    mkdirSync(join(dir, 'NativeMessagingHosts'), { recursive: true });
    writeFileSync(join(dir, 'NativeMessagingHosts', host + '.json'), data);
  }
  browser = await chromium.launchPersistentContext(profile, {
    env,
    channel: 'chromium',
    headless: true,
    args: [
      '--disable-extensions-except=' + ext,
      '--load-extension=' + ext,
      '--enable-unsafe-extension-debugging',
      '--disable-default-apps',
      '--no-first-run',
    ],
  });
  cdp = await browser.browser().newBrowserCDPSession();
  worker = browser.serviceWorkers()[0] || (await browser.waitForEvent('serviceworker', { timeout: 9000 }));
  assert.equal(worker.url(), 'chrome-extension://' + id + '/worker.js');
  await until(() => {
    const d = JSON.parse(execFileSync(agent, ['doctor'], { env }));
    return d.filesReady && d.lastHandshake;
  }, 'initial handshake');
  console.log('PASS  extension verified itself before a tab was shared');
  page = browser.pages()[0];
  await page.goto(endpoint + '/login');
  assert.equal(await page.locator('h1').textContent(), '已登录');
  await page.fill('#saved', 'USER_DRAFT');
  console.log('PASS  signed-in form in a temporary Chrome profile');
}
async function checkHud(bodyText) {
  const host = page.locator(hudSelector);
  assert.equal(await host.count(), 1);
  assert.deepEqual(
    await host.evaluate((el) => {
      const field = document.querySelector('#name');
      const r = field.getBoundingClientRect();
      return {
        pointerEvents: getComputedStyle(el).pointerEvents,
        hit: document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2)?.id,
        active: document.activeElement.id,
        body: document.body.innerText,
      };
    }),
    { pointerEvents: 'none', hit: 'name', active: 'saved', body: bodyText },
  );
  // A null JS shadowRoot alone would also pass if the HUD had no shadow tree.
  const session = await browser.newCDPSession(page);
  try {
    const { root } = await session.send('DOM.getDocument');
    const { nodeId } = await session.send('DOM.querySelector', {
      nodeId: root.nodeId,
      selector: hudSelector,
    });
    const { node } = await session.send('DOM.describeNode', { nodeId, depth: -1, pierce: true });
    assert.equal(node.shadowRoots[0].shadowRootType, 'closed');
    assert.match(JSON.stringify(node.shadowRoots[0]), /AI 智能填表/);
  } finally {
    await session.detach();
  }
}

async function checkPrivacy(client, tab) {
  await page.evaluate(() => {
    const fields = document.createElement('section');
    fields.id = 'privacy';
    fields.innerHTML =
      '<label>安全码<input required></label>' +
      '<label>遮罩字段<input style="-webkit-text-security:disc" value="MASKED_DRAFT"></label>' +
      '<label>示例甲<input value="sk-fixture-secret"></label>' +
      '<label>示例乙<input value="4111111111111111"></label>' +
      '<label>示例丙<input value="11010519491231002X"></label>';
    document.body.append(fields);
  });
  for (const options of [{}, { values: false }, { values: true }]) {
    const info = await client.call('read', { tab, text: true, ...options });
    for (const label of ['登录密码', '验证码', '证件号码', '安全码', '遮罩字段']) {
      assert.deepEqual(control(info, label), {
        label,
        type: label === '登录密码' ? 'password' : 'text',
        sensitive: true,
        manualOnly: true,
        writable: false,
        empty: label === '安全码',
      });
    }
    if (options.values) {
      assert.equal(control(info, '后半段').value, 'USER_DRAFT');
      for (const label of ['示例甲', '示例乙', '示例丙'])
        assert.equal(control(info, label).value, '[REDACTED]');
    } else {
      assert(info.controls.every((c) => !('value' in c)));
      assert.doesNotMatch(JSON.stringify(info), /USER_DRAFT/);
    }
  }
  const report = await client.call('review', { tab });
  assert.equal(report.missing, 2);
  assert.equal(report.manualRequired, 1);
  assert.deepEqual(
    report.issues.filter((i) => i.manualOnly),
    [{ label: '安全码', type: 'text', manualOnly: true, reason: 'manual_required' }],
  );
  assert.doesNotMatch(JSON.stringify(report), /USER_DRAFT/);
  await page.locator('#privacy').evaluate((el) => el.remove());
  console.log('PASS  opt-in values, redaction, metadata-only sensitive controls and manual review');
}

async function checkWait(client, tab) {
  for (const [condition, html] of [
    [{ filter: 'LiveControl' }, '<input aria-label="LiveControl">'],
    [{ text: 'Ready now' }, '<p>Ready now</p>'],
    [{ goneText: 'Still loading' }, ''],
  ]) {
    await page.evaluate(() => {
      const status = document.createElement('section');
      status.id = 'pending';
      status.textContent = 'Still loading';
      document.body.append(status);
    });
    const miss = await client.call('wait', { tab, ...condition, timeoutMs: 160 });
    assert.equal(miss.matched, false);
    assert.equal(miss.timedOut, true);
    const [hit] = await Promise.all([
      client.call('wait', { tab, ...condition, timeoutMs: 3000 }),
      wait(260).then(() =>
        page.evaluate((html) => {
          document.querySelector('#pending').innerHTML = html;
        }, html),
      ),
    ]);
    assert.equal(hit.matched, true);
    assert(hit.elapsedMs >= 100, 'wait must poll until the page changes');
    await page.locator('#pending').evaluate((el) => el.remove());
  }
  console.log('PASS  chrome_wait polls control, text and disappearing text; unmatched conditions time out');
}

async function run() {
  await start();
  const local = (cmd) => JSON.parse(execFileSync(agent, [cmd], { env, encoding: 'utf8' }));
  const a = await client();
  const linked = await a.call('tabs');
  assert.equal(linked.tabs.length, 0);
  assert(['ready_to_share', 'no_available_tab'].includes(linked.setup), JSON.stringify(linked));
  const rev = await page.evaluate(() => window.rev);
  const bodyText = await page.locator('body').innerText();
  assert.equal(await page.locator(hudSelector).count(), 0);
  await action(page);
  const first = await until(
    async () => (await a.call('tabs')).tabs.find((t) => t.state === 'active'),
    'toolbar action → native messaging → MCP',
  );
  const tab = first.tab;
  assert.equal(first.mode, 'fill');
  assert.equal(first.origin, endpoint);
  await checkHud(bodyText);
  console.log('PASS  real activeTab action and native messaging');
  if (mac) {
    const marker = join(temp, 'Library/Application Support/AI Desk/paused');
    writeFileSync(marker, '');
    await a.call('read', { tab }, false);
    await a.call('tabs', {}, false);
    unlinkSync(marker);
    console.log('PASS  Mac global pause enforced');
  }
  await page.evaluate(() => {
    const extra = document.createElement('section');
    extra.id = 'checks';
    extra.innerHTML =
      '<label>联系邮箱<input type="email" value="PRIVATE_BAD_EMAIL"></label>' +
      '<label>数量<input type="number" max="4" value="9"></label>' +
      '<label>类型一<input type="radio" name="set" required></label><label>类型二<input type="radio" name="set" required></label>' +
      '<label>隐藏项<input required style="display:none"></label>' +
      '<label>禁用项<input required disabled></label>' +
      '<label>验证问题<input required data-private></label>';
    document.body.append(extra);
    window.invalidEvents = 0;
    document.addEventListener('invalid', () => invalidEvents++, true);
  });
  await page.evaluate(() => {
    const section = document.getElementById('checks');
    const group = document.createElement('div');
    group.id = 'component-fixture';
    group.innerHTML =
      '<div class="el-form-item is-required"><b class="el-form-item__label">申请单位</b><input></div>' +
      '<div class="ant-form-item ant-form-item-has-error"><label class="ant-form-item-label">发件区域</label><input value="PRIVATE_BAD_REGION"></div>' +
      '<div role="combobox" aria-required="true" aria-label="申请类型" aria-placeholder="请选择类型">请选择类型</div>';
    section.append(group);
  });
  const customReview = await a.call('review', { tab });
  assert.equal(customReview.missing, 4);
  assert.equal(customReview.invalid, 3);
  assert.deepEqual(
    customReview.issues.slice(-3).map((r) => r.label),
    ['申请单位', '发件区域', '申请类型'],
  );
  assert(!customReview.issues.some((r) => r.target || r.ref));
  assert(!JSON.stringify(customReview).includes('PRIVATE_BAD_REGION'));
  await page.evaluate(() => document.querySelector('#component-fixture').remove());
  const beforeCheck = await page.evaluate(() => [invalidEvents, sent, events]);
  const issueReport = await a.call('review', { tab });
  assert.equal(issueReport.missing, 2);
  assert.equal(issueReport.invalid, 2);
  assert.deepEqual(
    issueReport.issues.map((x) => x.reason),
    ['missing', 'format', 'range', 'missing'],
  );
  assert(
    !JSON.stringify(issueReport).match(/PRIVATE_BAD_EMAIL|FAKE_PRIVATE|USER_DRAFT|隐藏项|禁用项|验证问题/),
  );
  assert.deepEqual(await page.evaluate(() => [invalidEvents, sent, events]), beforeCheck);
  await page.evaluate(() => {
    document.getElementById('checks').remove();
    setTimeout(() => {
      const f = document.createElement('input');
      f.id = 'later';
      f.setAttribute('aria-label', '稍后出现 DelayField');
      document.body.append(f);
    }, 330);
  });
  const delayed = await a.call('read', { tab, filter: 'delayfield', waitMs: 3000 });
  assert.equal(delayed.controls.length, 1);
  assert.equal(delayed.controls[0].label, '稍后出现 DelayField');
  assert.equal((await a.call('read', { tab, filter: 'absent-key', waitMs: 160 })).timedOut, true);
  console.log('PASS  review without values or invalid events, radio grouping, filtered wait and timeout');
  await checkPrivacy(a, tab);
  await checkWait(a, tab);
  const info = await a.call('read', { tab, text: true });
  assert(info.text.includes('已登录'));
  assert(info.controls.some((c) => c.label === '项目简介' && c.empty));
  assert.equal(first.code, tab.split('.')[1].slice(0, 6));
  assert(!JSON.stringify(info).match(/FAKE_PRIVATE|USER_DRAFT/));
  const name = ref(info, '服务名称'),
    notes = ref(info, '备注'),
    category = ref(info, '服务内容'),
    saved = ref(info, '后半段');
  assert.equal((await a.call('review', { tab })).missing, 1);
  const changes = [
    { ref: name, value: 'Example Studio' },
    { ref: category, value: '综合门户' },
    { ref: notes, value: '第一行\n第二行' },
  ];
  await a.call('fill', { tab, changes: [...changes, { ref: saved, value: 'overwritten' }] }, false);
  assert.equal(await page.inputValue('#name'), '');
  await a.call('fill', { tab, replace: true, changes: [{ ref: saved, value: 'overwrite' }] }, false);
  const preview = await a.call('fill', { tab, preview: true, changes });
  assert.equal(preview.preview, true);
  assert.deepEqual(preview.planned, [
    { label: '服务名称', type: 'text', willReplace: false, valuePreview: 'Example Studio' },
    { label: '服务内容', type: 'select-one', willReplace: false, valuePreview: '综合门户' },
    { label: '备注', type: 'textarea', willReplace: false, valuePreview: '第一行 第二行' },
  ]);
  assert.equal(await page.inputValue('#name'), '');
  for (const label of ['查看预览', '提交', '查看详情']) {
    const denied = await a.call('click', { tab, ref: ref(info, label) }, false);
    assert.match(denied.error, /未点击/);
  }
  assert.equal(await page.evaluate(() => clicks + sent), 0);
  const other = await browser.newPage();
  await other.goto(endpoint + '/form');
  await other.fill('#saved', 'other');
  const before = await other.evaluate(() => document.hasFocus());
  await a.call('fill', { tab, changes });
  assert.equal(await page.inputValue('#name'), 'Example Studio');
  assert.equal(await page.inputValue('#category'), 'nav');
  assert.equal(await page.inputValue('#notes'), '第一行\n第二行');
  assert(
    await page.locator('#notes').evaluate((el) => {
      const r = el.getBoundingClientRect();
      return document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2) === el;
    }),
    'the virtual cursor must not intercept clicks on the last filled control',
  );
  assert.equal(await page.inputValue('#saved'), 'USER_DRAFT');
  assert.equal(await page.evaluate(() => window.rev), rev);
  assert.equal(await page.evaluate(() => window.sent), 0);
  assert.equal(await other.inputValue('#saved'), 'other');
  assert.equal(await other.inputValue('#name'), '');
  assert.equal(await other.evaluate(() => document.hasFocus()), before);
  await a.call('fill', { tab, changes }, false);
  console.log('PASS  preflight, read-only preview, background fill, original draft, stale refs');
  await a.call('undo', { tab });
  assert.equal(await page.inputValue('#category'), '');
  assert.equal(await page.inputValue('#name'), '');
  assert.equal(await page.inputValue('#notes'), '');
  console.log('PASS  batch undo');
  await backgroundFill({ shared: page, work: other, client: a, worker, tab, ref });
  const b = await client();
  assert.equal((await b.call('tabs')).tabs.length, 0);
  await b.call('read', { tab }, false);
  const snapshot = await a.call('read', { tab });
  const stale = ref(snapshot, '备注');
  await page.evaluate(() => {
    const el = document.querySelector('#notes');
    el.replaceWith(el.cloneNode());
  });
  await a.call('fill', { tab, changes: [{ ref: stale, value: 'stale' }] }, false);
  const copy = await a.call('read', { tab });
  await a.call('fill', { tab, changes: [{ ref: ref(copy, '备注'), value: 'keep this' }] });
  const state = async (value) => (await a.call('tabs')).tabs.find((t) => t.tab === tab && t.state === value);
  await page.bringToFront();
  await page.evaluate(() => {
    window.humanEvents = [];
    for (const type of ['wheel', 'pointerdown', 'keydown', 'beforeinput']) {
      window.addEventListener(
        type,
        (e) => {
          if (e.isTrusted) humanEvents.push(type);
        },
        { capture: true, passive: true },
      );
    }
  });
  await page.mouse.move(10, 10);
  await page.mouse.wheel(0, 120);
  await page.waitForFunction(() => humanEvents.includes('wheel'));
  assert.equal((await a.call('review', { tab })).ok, true);
  assert(await state('active'));
  const waitingSince = Date.now();
  const waiting = a.call('read', { tab, filter: 'not-yet-in-this-page', waitMs: 5000 }, false);
  await wait(170);
  await page.locator('#notes').click();
  const interrupted = await waiting;
  assert.match(interrupted.error, /接手|交还/);
  assert(Date.now() - waitingSince < 3600, 'waiting should stop when a person takes over');
  assert(await page.evaluate(() => humanEvents.includes('pointerdown')));
  await until(() => state('paused'), 'pointer takeover');
  await page.keyboard.type('human');
  assert.equal(local('status').paused, 1);
  assert.match((await state('paused')).hint, /暂停/);
  await a.call('read', { tab }, false);
  assert.match(await page.inputValue('#notes'), /human/);
  await action(page);
  await until(() => state('active'), 'one click resume');
  await a.call('undo', { tab }, false);
  assert.match(await page.inputValue('#notes'), /human/);
  await page.evaluate(() => (humanEvents.length = 0));
  const pending = a.call('wait', { tab, text: 'never appears', timeoutMs: 8000 }, false);
  await wait(250);
  const takeover = Date.now();
  await page.keyboard.press('End');
  assert.match((await pending).error, /接手|交还/);
  assert(Date.now() - takeover < 2000, 'chrome_wait should abort promptly on keydown');
  assert.deepEqual(await page.evaluate(() => humanEvents), ['keydown']);
  assert(await state('paused'));
  await action(page);
  await until(() => state('active'), 'resume after keydown');
  // insertText dispatches trusted beforeinput without a preceding keydown.
  await page.evaluate(() => (humanEvents.length = 0));
  await page.keyboard.insertText('!');
  await until(() => state('paused'), 'beforeinput takeover', 2000);
  assert.deepEqual(await page.evaluate(() => humanEvents), ['beforeinput']);
  await action(page);
  await until(() => state('active'), 'resume after beforeinput');
  console.log(
    'PASS  trusted wheel stays active; pointerdown, keydown and beforeinput pause and cancel waits',
  );
  console.log('PASS  two clients isolated, stale node refused, human pause, guarded undo');
  await page.goto(endpoint + '/form-2');
  await until(() => state('active'), 'same-origin automatic continuation');
  const fresh = await a.call('read', { tab });
  await a.call('fill', { tab, changes: [{ ref: stale, value: 'n' }] }, false);
  await a.call('fill', { tab, changes: [{ ref: ref(fresh, '服务名称'), value: 'Demo' }] });
  const hub = await browser.newPage();
  hub.setDefaultTimeout(6000);
  hub.on('pageerror', (e) => console.error('dashboard error', e.message));
  await hub.goto('chrome-extension://' + id + '/dashboard.html');
  await hub.waitForSelector('#list .card', { timeout: 2500 });
  await hub.locator('[data-op=review]').click();
  await hub.waitForSelector('.report:not([hidden])');
  assert((await hub.locator('.report').textContent()).includes('缺 0 项'));
  if (process.env.AI_DESK_SCREENSHOTS) {
    mkdirSync('.work/shots', { recursive: true });
    await hub.setViewportSize({ width: 1180, height: 1120 });
    await hub.screenshot({ path: '.work/shots/activity.png', fullPage: true });
  }
  await hub.locator('[data-op=undo]').click();
  await until(async () => (await page.inputValue('#name')) === '', 'dashboard undo');
  await until(() => state('paused'), 'dashboard paused');
  await hub.locator('[data-mode]').selectOption('view');
  await until(async () => (await state('paused'))?.mode === 'view', 'keep pause on mode switch');
  await hub.locator('[data-op=review]').click();
  await hub.waitForSelector('.report:not([hidden])');
  assert.match(await hub.locator('.report').textContent(), /服务名称 · 必填未填/);
  await a.call('review', { tab }, false);
  await page.evaluate(() => {
    const original = document.getElementById('name');
    original.replaceWith(original.cloneNode(true));
  });
  await hub.locator('.report .locate').click();
  await hub.waitForFunction(() => document.querySelector('#toast').textContent.includes('字段已改变'), null, {
    timeout: 3000,
  });
  assert.equal(await page.evaluate(() => document.querySelector('#name').getAnimations().length), 0);
  await hub.locator('[data-op=resume]').click();
  await until(() => state('active'), 'dashboard resume');
  const viewed = await a.call('read', { tab });
  assert.equal(viewed.mode, 'view');
  assert.equal((await a.call('review', { tab })).missing, 1);
  await a.call('fill', { tab, changes: [{ ref: ref(viewed, '服务名称'), value: 'forbidden' }] }, false);
  await a.call('click', { tab, ref: ref(viewed, '查看预览') }, false);
  await a.call('scroll', { tab, dy: 200 }, false);
  assert.equal(await page.inputValue('#name'), '');
  assert.equal(await page.evaluate(() => clicks), 0);
  await page.evaluate(() => {
    document.querySelector('main').style.paddingTop = '1800px';
    window.focusCount = 0;
    document.querySelector('#name').addEventListener('focus', () => focusCount++);
  });
  await hub.locator('[data-op=review]').click();
  await hub.waitForSelector('.report .locate');
  await a.call('review', { tab });
  await hub.evaluate(() => refresh());
  assert.equal(await hub.locator('.report .locate').count(), 1, 'read-only poll must preserve active report');
  if (process.env.AI_DESK_SCREENSHOTS) {
    await hub.waitForSelector('#toast', { state: 'hidden' });
    await hub.screenshot({ path: '.work/shots/report.png', fullPage: true });
  }
  await hub.locator('.report .locate').click();
  await until(() => state('paused'), 'locate pauses automation');
  await page.waitForFunction(() => window.scrollY > 500 && document.visibilityState === 'visible', null, {
    timeout: 3500,
  });
  assert.equal(await page.evaluate(() => focusCount + sent + clicks), 0);
  assert.equal(await page.inputValue('#name'), '');
  await hub.bringToFront();
  await hub.locator('[data-op=resume]').click();
  await until(() => state('active'), 'resume after locate');
  console.log('PASS  guided field location, stale report refusal, pause and no focus/click');
  await hub.locator('[data-mode]').selectOption('fill');
  await until(async () => (await state('active'))?.mode === 'fill', 'back to fill');
  console.log('PASS  local form report while paused, mode switch, read-only enforced');
  await hub.locator('input[value=interact]').check();
  await hub.waitForFunction(() => document.querySelector('#toast').textContent.includes('已保存'));
  assert.equal((await state('active')).mode, 'fill');
  assert.equal(await page.locator(hudSelector).count(), 1);
  await a.call('release', { tab });
  await until(async () => !(await a.call('tabs')).tabs.length, 'release');
  await page.locator(hudSelector).waitFor({ state: 'detached', timeout: 3000 });
  assert.equal(await page.locator('h1').textContent(), '已登录');
  console.log('PASS  same-origin continuity, dashboard undo and pause, release preserves page');
  await action(page);
  const second = await until(
    async () => (await a.call('tabs')).tabs.find((t) => t.state === 'active'),
    'interactive',
  );
  assert.equal(second.mode, 'interact');
  const interactive = await a.call('read', { tab: second.tab });
  await a.call('click', { tab: second.tab, ref: ref(interactive, '查看预览') });
  assert.equal(await page.evaluate(() => window.clicks), 1);
  await a.call('click', { tab: second.tab, ref: ref(interactive, '查看预览') }, false);
  await background({ shared: page, work: other, client: a, worker, tab: second.tab, ref, local });
  const next = async () => a.call('read', { tab: second.tab });
  const getRef = async (label) => ref(await next(), label);
  const click = async (label) => a.call('click', { tab: second.tab, ref: await getRef(label) });
  await click('项目类型');
  await click('应用工具');
  assert.equal(await page.locator('#menu').textContent(), '应用工具');
  await page.evaluate(() => {
    document.querySelector('#sibling').value = 'Existing';
  });
  await a.call(
    'fill',
    { tab: second.tab, changes: [{ ref: await getRef('项目简介'), value: 'changed' }] },
    false,
  );
  const replacement = await a.call('fill', {
    tab: second.tab,
    preview: true,
    replace: true,
    changes: [{ ref: await getRef('项目简介'), value: 'changed' }],
  });
  assert.deepEqual(replacement.planned, [
    { label: '项目简介', type: 'text', willReplace: true, valuePreview: 'changed' },
  ]);
  assert.equal(await page.inputValue('#sibling'), 'Existing');
  await a.call('fill', {
    tab: second.tab,
    changes: [{ ref: await getRef('项目简介'), value: 'changed' }],
    replace: true,
  });
  assert.equal(await page.inputValue('#sibling'), 'changed');
  await a.call('undo', { tab: second.tab });
  assert.equal(await page.inputValue('#sibling'), 'Existing');
  console.log('PASS  sibling labels, private fields, custom select, explicit replace and undo');
  for (let i = 1; i <= 6; i++) {
    const batch = await a.call('fill', {
      tab: second.tab,
      replace: true,
      changes: [{ ref: await getRef('项目简介'), value: 'batch' + i }],
    });
    assert.equal(batch.undoDepth, Math.min(i, 5));
  }
  for (let i = 5; i > 0; i--) {
    const undone = await a.call('undo', { tab: second.tab });
    assert.equal(undone.undoDepth, i - 1);
    assert.equal(await page.inputValue('#sibling'), 'batch' + i);
  }
  await a.call('undo', { tab: second.tab }, false);
  console.log('PASS  five-batch local undo limit and value restoration');
  const current = await next();
  await page.evaluate(() =>
    document.querySelector('#notes').addEventListener(
      'input',
      () => {
        document.querySelector('#sibling').value = 'server updated';
      },
      { once: true },
    ),
  );
  const partial = await a.call(
    'fill',
    {
      tab: second.tab,
      replace: true,
      changes: [
        { ref: ref(current, '备注'), value: 'start' },
        { ref: ref(current, '项目简介'), value: 'do not apply' },
      ],
    },
    false,
  );
  assert.deepEqual(partial.attempted, ['备注']);
  assert.equal(await page.inputValue('#sibling'), 'server updated');
  await a.call('undo', { tab: second.tab });
  assert.equal(await page.inputValue('#sibling'), 'server updated');
  console.log('PASS  stop after site mutates next field without clobbering it');
  await a.stop();
  await until(
    async () => (await b.call('tabs')).tabs.find((t) => t.tab === second.tab && !t.claimed),
    'MCP reconnect',
  );
  await b.call('read', { tab: second.tab });
  await page.goto(endpoint.replace('127.0.0.1', 'localhost') + '/foreign');
  await until(async () => !(await b.call('tabs')).tabs.length, 'cross origin release');
  await b.call('read', { tab: second.tab }, false);
  console.log('PASS  interactive mode, click replay prevention, MCP reconnect, cross-origin release');
  await action(other);
  await until(async () => (await b.call('tabs')).tabs.length === 1, 'share other');
  await action(page);
  await until(async () => (await b.call('tabs')).tabs.length === 2, 'two tabs');
  await hub.bringToFront();
  await hub.waitForFunction(() => document.querySelectorAll('#list .card').length === 2);
  await hub.locator('#pauseAll').click();
  await until(
    async () => (await b.call('tabs')).tabs.filter((t) => t.state === 'paused').length === 2,
    'pause all',
  );
  await hub.locator('#stopAll').click();
  await until(async () => !(await b.call('tabs')).tabs.length, 'release all');
  assert.equal(await other.inputValue('#saved'), 'other');
  if (process.env.AI_DESK_SCREENSHOTS) {
    await hub.locator('input[value=fill]').check();
    await hub.waitForSelector('#empty');
    await hub.waitForSelector('#toast', { state: 'hidden' });
    await hub.screenshot({ path: '.work/shots/dashboard.png', fullPage: true });
    await hub.setViewportSize({ width: 390, height: 1660 });
    await hub.screenshot({ path: '.work/shots/mobile.png', fullPage: true });
    assert(await hub.evaluate(() => document.body.scrollWidth <= innerWidth));
  }
  console.log('PASS  two tabs, end all, dashboard layout');
  await action(other);
  await until(async () => (await b.call('tabs')).tabs.length === 1, 'desktop share');
  assert.equal(local('status').tabs, 1);
  assert.equal(local('stop').tabs, 1);
  assert.equal((await b.call('tabs')).tabs.length, 0);
  assert.equal(await other.inputValue('#saved'), 'other');
  console.log('PASS  desktop status and stop with draft left open');
  {
    execFileSync(agent, ['unregister'], { env });
    assert(!JSON.parse(execFileSync(agent, ['doctor'], { env })).registered);
    createdRegistry = false;
    console.log('PASS  remove registration');
  }
}
try {
  await run();
} catch (err) {
  console.error(err);
  if (worker)
    console.error(
      await worker
        .evaluate(async () => ({
          issue: (await chrome.storage.session.get('issue')).issue,
          ext: chrome.runtime.id,
        }))
        .catch(() => ({})),
    );
  process.exitCode = 1;
} finally {
  await browser?.close().catch(() => {});
  for (const p of clients) if (p.exitCode == null) p.stdin.end();
  server.close();
  if (createdRegistry) execFileSync(agent, ['unregister'], { env });
  rmSync(temp, { recursive: true, force: true, maxRetries: 3 });
}
