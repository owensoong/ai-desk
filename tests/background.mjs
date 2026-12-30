// A person types in one tab while a real MCP client works in another.
// Everything runs inside Chrome for Testing and a temporary test profile.
import assert from 'node:assert/strict';

// Keep typing until the slowest operation completes. A final active-tab query
// alone would miss a brief switch to another tab and back.
async function whileTyping({ work, worker }, run) {
  await work.bringToFront();
  await work.locator('#notes').fill('');
  await work.locator('#notes').focus();
  await work.evaluate(() => {
    window.interrupts = [];
    window.trackInterrupt = (e) => interrupts.push(e.type);
    for (const type of ['blur', 'visibilitychange', 'pagehide', 'focusout'])
      window.addEventListener(type, trackInterrupt, true);
  });
  const active = await worker.evaluate(async () => {
    const [a] = await chrome.tabs.query({ active: true, currentWindow: true });
    self.activations = [];
    self.created = [];
    self.trackFocus = (e) => self.activations.push(e.tabId);
    self.trackNew = (t) => self.created.push({ id: t.id, active: t.active });
    chrome.tabs.onActivated.addListener(self.trackFocus);
    chrome.tabs.onCreated.addListener(self.trackNew);
    return a.id;
  });
  const sentence = 'Writing notes while my assistant works on a different tab. ';
  let done = false,
    typed = '';
  const input = async () => {
    while (!done) {
      const char = sentence[typed.length % sentence.length];
      await work.keyboard.type(char, { delay: 12 });
      typed += char;
    }
  };
  let last = 0;
  async function checkpoint(expectedTabs = 0) {
    const state = await worker.evaluate(async () => ({
      active: (await chrome.tabs.query({ active: true, currentWindow: true }))[0].id,
      activations: self.activations,
      created: self.created.map((t) => t.active),
    }));
    assert.deepEqual(state, { active, activations: [], created: Array(expectedTabs).fill(false) });
    await work.waitForFunction((n) => document.querySelector('#notes').value.length > n, last, {
      timeout: 2500,
    });
    last = (await work.inputValue('#notes')).length;
    assert.deepEqual(await work.evaluate(() => interrupts), []);
  }
  const actions = async () => {
    try {
      await checkpoint();
      await run(checkpoint);
    } finally {
      done = true;
    }
  };
  await Promise.all([input(), actions()]);
  const state = await work.evaluate(() => {
    for (const type of ['blur', 'visibilitychange', 'pagehide', 'focusout'])
      window.removeEventListener(type, trackInterrupt, true);
    return {
      text: document.querySelector('#notes').value,
      active: document.activeElement.id,
      caret: [document.activeElement.selectionStart, document.activeElement.selectionEnd],
      interrupts,
      visible: document.visibilityState,
    };
  });
  assert.deepEqual(state, {
    text: typed,
    active: 'notes',
    caret: [typed.length, typed.length],
    interrupts: [],
    visible: 'visible',
  });
  assert.deepEqual(
    await worker.evaluate(() => {
      chrome.tabs.onActivated.removeListener(self.trackFocus);
      chrome.tabs.onCreated.removeListener(self.trackNew);
      return self.activations;
    }),
    [],
  );
  console.log(
    'PASS  uninterrupted foreground typing (' + typed.length + ' chars), caret and active tab unchanged',
  );
}

async function pressKeys({ shared, client, tab, ref }, mode) {
  await shared.evaluate(() => {
    window.keyLog = [];
    const menu = document.querySelector('#menu');
    for (const type of ['keydown', 'keypress', 'keyup'])
      menu.addEventListener(type, (e) => keyLog.push(e.type + ':' + e.key));
  });
  const expected = [];
  for (const key of mode === 'fill' ? ['ArrowDown', 'Escape', 'Enter'] : ['Enter']) {
    const target = ref(await client.call('read', { tab }), '项目类型');
    const allowed = mode === 'interact' || key !== 'Enter';
    const result = await client.call('press', { tab, ref: target, key }, allowed);
    if (allowed) {
      assert.equal(result.dispatched, true);
      expected.push('keydown:' + key);
      if (key === 'Enter') expected.push('keypress:Enter');
      expected.push('keyup:' + key);
    } else assert.match(result.error, /不允许此按键/);
    assert.deepEqual(await shared.evaluate(() => keyLog), expected);
  }
}

export async function backgroundFill(ctx) {
  const { shared, client, tab, ref } = ctx;
  await shared.evaluate(() => {
    const section = document.createElement('section');
    section.id = 'fill-test';
    section.innerHTML =
      '<iframe src="/frame"></iframe>' +
      '<div id="editor" contenteditable="true" aria-required="true" style="min-height:2em"></div>' +
      '<div class="el-select__wrapper">地区选单</div><div class="ant-select-selector">分类选单</div>' +
      '<div role="combobox">颜色选单</div><div role="switch">自动更新</div><div role="tab">基本资料</div>' +
      '<div role="option">确认付款</div><div role="option">删除项目</div>';
    window.widgetClicks = [];
    section.addEventListener('click', (e) => widgetClicks.push(e.target.textContent));
    document.body.append(section);
  });
  const frame = shared.frameLocator('#fill-test iframe');
  await frame.locator('#address').waitFor();
  const read = (options) => client.call('read', { tab, ...options });
  const fill = async (label, value) =>
    client.call('fill', { tab, changes: [{ ref: ref(await read(), label), value }] });
  await whileTyping(ctx, async (checkpoint) => {
    await shared.evaluate(() => {
      window.focusEvents = [];
      for (const doc of [document, document.querySelector('#fill-test iframe').contentDocument])
        doc.addEventListener('focus', (e) => focusEvents.push(e.target.id), true);
    });
    const snapshot = await read();
    assert.equal(snapshot.mode, 'fill');
    assert.equal(snapshot.attachedFrames, 1);
    const address = ref(snapshot, '内嵌地址');
    const button = ref(snapshot, '内嵌预览');
    assert.match(address, /^f\d+:/);
    assert.equal(button.split(':')[0], address.split(':')[0]);
    const editor = snapshot.controls.find((c) => c.type === 'contenteditable');
    assert(editor.writable && editor.empty);
    const review = await client.call('review', { tab });
    assert.equal(review.attachedFrames, 1);
    assert.equal(review.frames, 0);
    const issue = review.issues.find((i) => i.label === '内嵌地址');
    assert.equal(issue.reason, 'missing');
    assert(address.startsWith('f' + issue.frameId + ':'));
    assert(review.issues.some((i) => i.label === editor.label && i.reason === 'missing'));
    const mixed = await client.call(
      'fill',
      {
        tab,
        changes: [
          { ref: editor.ref, value: 'no' },
          { ref: address, value: 'no' },
        ],
      },
      false,
    );
    assert.match(mixed.error, /同一文档/);
    const draft = 'RICH_DRAFT <b>plain text</b>';
    await fill(editor.label, draft);
    assert.equal(await shared.locator('#editor').textContent(), draft);
    assert.equal(await shared.evaluate(() => document.activeElement.id), 'saved');
    const after = await read({ text: true });
    assert.doesNotMatch(JSON.stringify(after), /RICH_DRAFT/);
    const rich = after.controls.find((c) => c.type === 'contenteditable');
    assert.equal(rich.label, editor.label);
    assert.equal(rich.empty, false);
    assert.equal(
      (await read({ values: true })).controls.find((c) => c.type === 'contenteditable').value,
      draft,
    );
    assert.equal((await fill('内嵌地址', 'Shanghai')).undoDepth, 2);
    assert.equal(await frame.locator('#address').inputValue(), 'Shanghai');
    assert.equal(
      await frame.locator('#address').evaluate((el) => el.ownerDocument.activeElement === el),
      false,
    );
    const filled = await client.call('review', { tab });
    assert.equal(filled.missing, review.missing - 2);
    assert.doesNotMatch(JSON.stringify(filled), /RICH_DRAFT|Shanghai/);
    await checkpoint();
    await pressKeys(ctx, 'fill');
    const widgets = ['地区选单', '分类选单', '颜色选单', '自动更新', '基本资料'];
    for (const label of ['项目类型', '应用工具', '接收通知', '标准版', ...widgets]) {
      const result = await client.call('click', { tab, ref: ref(await read(), label) });
      assert.equal(result.undoDepth, 2);
    }
    for (const label of ['确认付款', '删除项目']) {
      const denied = await client.call('click', { tab, ref: ref(await read(), label) }, false);
      assert.match(denied.error, /未点击/);
    }
    assert.deepEqual(await shared.evaluate(() => widgetClicks), widgets);
    assert.equal(await shared.locator('#menu').textContent(), '应用工具');
    assert(await shared.locator('#notify').isChecked());
    assert(await shared.locator('#standard').isChecked());
    assert.equal((await client.call('undo', { tab })).undoDepth, 1);
    assert.equal(await frame.locator('#address').inputValue(), '');
    assert.equal(await shared.locator('#editor').textContent(), draft);
    assert.equal((await client.call('undo', { tab })).undoDepth, 0);
    assert.equal(await shared.locator('#editor').textContent(), '');
    assert.deepEqual(await shared.evaluate(() => focusEvents), []);
    assert.equal(await shared.evaluate(() => document.activeElement.id), 'saved');
    await fill('内嵌地址', 'original');
    await frame.locator('#address').evaluate((el) => (el.value = 'page changed'));
    const guarded = await client.call('undo', { tab }, false);
    assert.match(guarded.error, /有变化/);
    assert.equal(guarded.undoDepth, 0);
    assert.equal(await frame.locator('#address').inputValue(), 'page changed');
    await checkpoint();
  });
  await shared.locator('#fill-test').evaluate((el) => el.remove());
  console.log('PASS  fill-mode widgets, press, rich text, frame routing and guarded cross-document undo');
}

async function backgroundTabs(ctx, checkpoint) {
  const { shared, worker, client, tab, ref } = ctx;
  const origin = new URL(shared.url()).origin;
  const { siteGranted } = (await client.call('tabs')).tabs.find((t) => t.tab === tab);
  const open = async (path, operation) => {
    const [page, result] = await Promise.all([
      shared.context().waitForEvent('page', { timeout: 12000 }),
      operation(),
    ]);
    await page.waitForURL(origin + path, { timeout: 5000 });
    assert.equal(await page.locator('main p').textContent(), '原始表单');
    assert.equal(
      await worker.evaluate(async () => (await chrome.tabs.get(self.created.at(-1).id)).active),
      false,
    );
    const list = (await client.call('tabs')).tabs;
    if (siteGranted) {
      const child = list.find((t) => t.code === result.code);
      assert(child && child.tab !== tab);
      if (path === '/new-tab') assert.equal(child.tab, result.tab);
      assert.equal((await client.call('read', { tab: child.tab })).mode, 'interact');
      await client.call('release', { tab: child.tab });
    } else {
      // activeTab belongs to the original tab only. Creation still succeeds,
      // but the new page cannot be handed off without optional site access.
      assert.deepEqual(
        list.map((t) => t.tab),
        [tab],
      );
      if (path === '/new-tab') assert.match(result.error, /已在后台打开，但无法接管/);
      else assert.equal(result.shared, false);
    }
    await page.close();
    return result;
  };
  await open('/new-tab', () => client.call('open_tab', { tab, url: origin + '/new-tab' }, siteGranted));
  await checkpoint(1);
  const link = ref(await client.call('read', { tab }), '新标签');
  const clicked = await open('/outside', () => client.call('click', { tab, ref: link }));
  assert.equal(clicked.opened, true);
  await checkpoint(2);
}

async function navigate(ctx, checkpoint) {
  const { shared, client, tab, ref } = ctx;
  const original = shared.url();
  const origin = new URL(original).origin;
  const target = origin + '/next';
  for (const [action, expected] of [
    ['goto', target],
    ['back', original],
    ['forward', target],
    ['reload', target],
  ]) {
    const previous = await shared.evaluate(() => window.rev);
    const result = await client.call('navigate', {
      tab,
      action,
      ...(action === 'goto' ? { url: target } : {}),
    });
    assert.equal(result.state, 'active');
    assert.equal(result.origin, origin);
    assert.equal(shared.url(), expected, action);
    assert.notEqual(await shared.evaluate(() => window.rev), previous, action);
    const read = await client.call('read', { tab, text: true });
    assert.equal(read.mode, 'interact');
    assert(read.text.includes(expected === target ? '下一页表单' : '原始表单'), action);
    ref(read, '服务名称');
    assert.equal(await shared.locator('ai-desk-hud[data-aidesk-hud]').count(), 1);
    await checkpoint(2);
  }
}

export async function background(ctx) {
  const { shared, client, tab, ref, local } = ctx;
  await shared.evaluate(() => {
    const section = document.createElement('section');
    section.id = 'quiet-test';
    section.innerHTML =
      '<input aria-label="后台草稿" id="bg-draft">' +
      '<button type="button" id="bg-button">后台计算</button>' +
      '<a href="/outside" target="_blank">新标签</a>' +
      '<a href="http://localhost/foreign" target="_blank">跨站新标签</a>' +
      '<a href="http://localhost/foreign" target="report">跨站指定窗口</a>' +
      '<a href="/export" download="test">下载报告</a>' +
      '<a href="mailto:example@example.invalid">外部邮件</a>' +
      '<a href="tel:12345">外部电话</a>' +
      '<a href="/outside" id="delayed">变化链接</a>' +
      '<a href="/outside" id="inherited">继承目标</a>' +
      '<form target="_blank" action="/post"><button>新窗口提交</button></form>' +
      '<form action="/post"><button formtarget="preview">指定窗口提交</button></form>' +
      '<label><input type="file" aria-label="文件输入"><span role="button">浏览文件</span></label>' +
      '<div style="height:1900px"></div>';
    document.body.append(section);
    window.bgSignals = { clicked: 0, unexpected: 0 };
    section.addEventListener('click', (e) => {
      if (e.target.id === 'bg-button') window.bgSignals.clicked++;
      else window.bgSignals.unexpected++;
      e.preventDefault(); // If a protection regresses, never actually leave the test site.
    });
  });
  const rev = await shared.evaluate(() => window.rev);
  const read = () => client.call('read', { tab });
  const item = async (label) => ref(await read(), label);
  await whileTyping(ctx, async (checkpoint) => {
    await pressKeys(ctx, 'interact');
    await client.call('review', { tab });
    await client.call('fill', { tab, changes: [{ ref: await item('后台草稿'), value: 'Background' }] });
    assert.equal(await shared.inputValue('#bg-draft'), 'Background');
    await client.call('undo', { tab });
    assert.equal(await shared.inputValue('#bg-draft'), '');
    await client.call('click', { tab, ref: await item('后台计算') });
    assert.equal(await shared.evaluate(() => window.bgSignals.clicked), 1);
    await client.call('scroll', { tab, dy: 100 });
    await checkpoint();
    assert(!(await read()).controls.some((c) => c.type === 'file' || c.label === '文件输入'));
    for (const label of [
      '跨站新标签',
      '跨站指定窗口',
      '下载报告',
      '外部邮件',
      '外部电话',
      '新窗口提交',
      '指定窗口提交',
      '浏览文件',
      '变化链接',
      '继承目标',
    ]) {
      const handle = await item(label);
      if (label === '变化链接')
        await shared.evaluate(() => (document.querySelector('#delayed').target = '_blank'));
      if (label === '继承目标')
        await shared.evaluate(() => {
          const base = document.createElement('base');
          base.target = '_blank';
          base.id = 'test-base';
          document.head.append(base);
        });
      const blocked = await client.call('click', { tab, ref: handle }, false);
      assert.match(blocked.error, /未点击|重新读取/);
    }
    await shared.locator('#test-base').evaluate((el) => el.remove());
    for (const url of ['http://localhost/foreign', 'mailto:example@example.invalid'])
      await client.call('open_tab', { tab, url }, false);
    await checkpoint();
    await backgroundTabs(ctx, checkpoint);
    assert.deepEqual(await shared.evaluate(() => window.bgSignals), { clicked: 1, unexpected: 0 });
    assert.equal(await shared.evaluate(() => window.rev), rev);
    await navigate(ctx, checkpoint);
  });
  assert.equal(local('status').claimed, 1);
  console.log(
    'PASS  background Enter, review/fill/undo/click/scroll, blocked targets, inactive tabs and navigation',
  );
}
