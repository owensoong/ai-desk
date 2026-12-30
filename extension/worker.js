const host = 'local.aidesk.chrome';
const sessions = new Map();
let port = null,
  connecting = null,
  issue = '';
const error = (message) => ({ ok: false, error: message });
const online = (s) => sessions.get(s.id) === s;
const visible = (s) => ({
  tab: s.token,
  code: s.token.slice(0, 6),
  origin: s.origin,
  site: s.site,
  siteGranted: s.siteGranted,
  scope: s.scope,
  state: s.state,
  mode: s.mode,
  claimed: !!s.owner,
  ...(s.state === 'paused' ? { hint: 'AI 已暂停。等待用户在原页点一下扩展图标继续，无需重新登录。' } : {}),
  ...undoState(s),
});
const all = () => [...sessions.values()];
const modes = { fill: '智能填表', interact: '全权托管', view: '只读检查' };
const title = (mode) => modes[mode];
const dashboard = chrome.runtime.getURL('dashboard.html');
const suffixes = new Set(
  'com.cn net.cn org.cn gov.cn edu.cn ac.cn co.uk org.uk gov.uk com.au co.jp ne.jp or.jp com.hk com.tw com.sg co.kr com.br co.in co.nz'.split(
    ' ',
  ),
);
function siteScope(url) {
  try {
    const u = new URL(url);
    if (!/^https?:$/.test(u.protocol) || u.username || u.password) return null;
    const { origin, hostname: host } = u;
    const parts = host.split('.');
    const count = suffixes.has(parts.slice(-2).join('.')) ? 3 : 2;
    if (parts.length < count || parts.includes('') || /^\d+(?:\.\d+){3}$/.test(host) || host.startsWith('['))
      return { origin, site: host, pattern: origin + '/*' };
    const site = parts.slice(-count).join('.');
    return { origin, site, pattern: u.protocol + '//*.' + site + '/*' };
  } catch {
    return null;
  }
}
const activeOrigin = (url) => siteScope(url)?.origin;
function sameSite(url, s) {
  const scope = siteScope(url);
  return !!scope && scope.site === s.site && scope.pattern === siteScope(s.origin)?.pattern;
}
function allowed(url, s) {
  return activeOrigin(url) === s.origin || (s.siteGranted && sameSite(url, s));
}
function setGrant(s, granted) {
  s.siteGranted = !!granted;
  s.scope = granted ? 'site' : 'origin';
}
async function hasGrant(scope) {
  try {
    return !!(await chrome.permissions?.contains({ origins: [scope.pattern] }));
  } catch {
    return false;
  }
}
async function grantSite(scope, request = false) {
  if (!scope || !chrome.permissions) return error('无法申请本站权限。');
  if (request && !(await chrome.permissions.request({ origins: [scope.pattern] })))
    return error('未授权，仍仅接管当前来源。');
  const granted = await hasGrant(scope);
  for (const s of all()) if (sameSite(scope.origin, s)) setGrant(s, granted);
  return granted ? { ok: true } : error('请在标签页管理中授权本站跨子域。');
}
chrome.permissions?.onRemoved?.addListener(async ({ origins }) => {
  if (!origins?.length) return;
  for (const s of all()) {
    if (s.siteGranted && !(await hasGrant(siteScope(s.origin)))) {
      setGrant(s, false);
      close(s);
    }
  }
});
const live = (s, epoch) => online(s) && s.epoch === epoch && s.state === 'active';
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const interrupted = () => error('页面已变化或你已接手，已停止操作。');
function undoState(s) {
  return { canUndo: !!s.undoFrameStack.length, undoDepth: s.undoFrameStack.length };
}
function syncUndo(s, doc, depth) {
  if (!Number.isInteger(depth)) return;
  let count = s.undoFrameStack.filter((id) => id === doc).length;
  s.undoFrameStack = s.undoFrameStack.filter((id) => id !== doc || count-- <= depth);
}
async function badge(id, text, color, hint) {
  try {
    await Promise.all([
      chrome.action.setBadgeText({ tabId: id, text }),
      chrome.action.setBadgeBackgroundColor({ tabId: id, color }),
      chrome.action.setTitle({ tabId: id, title: hint }),
    ]);
  } catch {} // tab already closed
}
function show(s) {
  if (!online(s)) return;
  if (s.state === 'paused') return badge(s.id, '停', '#936009', 'AI 已暂停 · 点一下继续');
  if (s.state === 'loading') return badge(s.id, '…', '#55657b', '正在核对网页');
  return badge(
    s.id,
    s.mode === 'view' ? '读' : s.mode === 'fill' ? '补' : 'AI',
    s.mode === 'view' ? '#6751ba' : s.mode === 'fill' ? '#007761' : '#2353ca',
    title(s.mode) + ' · ' + s.token.slice(0, 6) + ' · 点一下暂停，右键结束',
  );
}
// Private UI revision. A status poll or read-only review must not erase a
// report while the user is acting on it. Mutations and navigation expire it.
function revision(s) {
  return s.epoch + '/' + (s.edits || 0);
}
function record(s, message) {
  s.log.unshift({ time: Date.now(), message });
  s.log.length = Math.min(8, s.log.length);
}
function message(s, op, args, docId = s.doc) {
  const frame = s.docs.get(docId);
  if (!frame || (op !== 'stop' && !allowed(frame.origin, s))) return Promise.reject(Error('no document'));
  return chrome.tabs.sendMessage(
    s.id,
    { op, origin: frame.origin, session: s.token, epoch: s.epoch, mode: s.mode, args },
    { documentId: docId },
  );
}
function broadcast(s, op) {
  for (const doc of s.docs.keys()) message(s, op, undefined, doc).catch(() => {});
}
function close(s) {
  if (!online(s)) return;
  sessions.delete(s.id);
  s.epoch++;
  broadcast(s, 'stop');
  badge(s.id, '', '#007761', '交给 AI Desk · 右键选择模式');
  if (!sessions.size)
    setTimeout(() => {
      if (!sessions.size && port && !connecting) {
        const p = port;
        port = null;
        p.disconnect();
      }
    }, 1500);
}
function pause(s, reason) {
  if (!online(s)) return;
  s.navigation = null;
  s.state = 'paused';
  s.epoch++;
  s.globalPause = reason === '已全局暂停';
  broadcast(s, 'pause');
  record(s, reason);
  show(s);
}
function announce(id, why) {
  issue = why;
  chrome.storage.session.set({ issue: why }).catch(() => {});
  badge(id, '!', '#b94230', why + ' · 右键查看标签页管理');
}
function ensureHost() {
  if (connecting) return connecting;
  if (port) return Promise.resolve();
  connecting = new Promise((resolve, reject) => {
    const p = chrome.runtime.connectNative(host);
    port = p;
    const timer = setTimeout(() => {
      if (port === p) {
        port = null;
        p.disconnect();
      }
      reject(Error('启动本机连接超时，请重新运行安装程序。'));
    }, 4500);
    p.onDisconnect.addListener(() => {
      clearTimeout(timer);
      const why = chrome.runtime.lastError?.message
        ? '无法连接本机助手，请运行 AI Desk 安装程序。'
        : '本机助手已断开，请在原标签页重新交接。';
      if (port === p) {
        port = null;
        for (const s of all()) {
          close(s);
          announce(s.id, why);
        }
      }
      reject(Error(why));
    });
    p.onMessage.addListener((msg) => {
      if (p !== port) return;
      if (msg.op === 'ready') {
        if (msg.version !== chrome.runtime.getManifest().version) {
          clearTimeout(timer);
          port = null;
          p.disconnect();
          reject(Error('扩展和本机助手版本不同，请从同一安装包更新。'));
        } else p.postMessage({ op: 'hello', version: msg.version });
        return;
      }
      if (msg.op === 'linked') {
        clearTimeout(timer);
        resolve();
        return;
      }
      if (msg.op === 'disconnect') {
        for (const s of all())
          if (s.owner === msg.client) {
            s.owner = null;
            record(s, 'AI 已断开，可以重新连接');
          }
        return;
      }
      handle(msg)
        .catch(() => error('操作结果未知，请检查原页。'))
        .then((result) => {
          if (port === p) p.postMessage({ id: msg.id, result });
        })
        .catch(() => {});
    });
  }).finally(() => {
    connecting = null;
  });
  return connecting;
}

function newSession(id, scope, mode, owner = null) {
  const s = {
    id,
    origin: scope.origin,
    site: scope.site,
    mode,
    owner,
    token: crypto.randomUUID(),
    state: 'loading',
    epoch: 0,
    docs: new Map(),
    frameById: new Map(),
    undoFrameStack: [],
    log: [],
  };
  setGrant(s, false);
  sessions.set(id, s);
  return s;
}

// Refreshing the frame list must preserve live refs, review targets and a human pause.
async function attach(s, refresh = false) {
  if (!online(s)) return false;
  if (!refresh) {
    s.state = 'loading';
    s.epoch++;
    s.globalPause = false;
    show(s);
  }
  const epoch = s.epoch;
  const valid = () => online(s) && epoch === s.epoch;
  try {
    const inject = (target) =>
      chrome.scripting.executeScript({ target, files: ['page.js'], world: 'ISOLATED' });
    let frames;
    try {
      frames = await inject({ tabId: s.id, allFrames: true });
    } catch {
      if (!valid()) return false;
      frames = await inject({ tabId: s.id });
    }
    if (!valid()) return false;
    const main = frames.find((f) => f.frameId === 0);
    if (!main?.documentId || main.result !== s.origin || (refresh && main.documentId !== s.doc))
      throw Error();
    const docs = new Map(),
      byId = new Map();
    for (const { frameId, documentId, result: origin } of frames.sort((a, b) => a.frameId - b.frameId)) {
      if (!documentId || !origin || origin !== activeOrigin(origin) || !allowed(origin, s)) continue;
      docs.set(documentId, { frameId, origin });
      byId.set(frameId, documentId);
    }
    const previous = s.docs;
    for (const id of previous.keys()) if (!docs.has(id)) message(s, 'stop', {}, id).catch(() => {});
    s.doc = main.documentId;
    s.docs = docs;
    s.frameById = byId;
    await Promise.all(
      [...docs].map(async ([doc, frame]) => {
        if (refresh && previous.has(doc)) return;
        const result = await message(s, 'start', { site: s.site, siteGranted: s.siteGranted }, doc).catch(
          () => null,
        );
        if (!valid()) return;
        if (!result?.ok) {
          if (doc === s.doc) throw Error();
          docs.delete(doc);
          byId.delete(frame.frameId);
        } else syncUndo(s, doc, result.undoDepth);
      }),
    );
    if (!valid()) return false;
    s.undoFrameStack = s.undoFrameStack.filter((doc) => docs.has(doc));
    if (!refresh) {
      s.state = 'active';
      show(s);
    }
    return true;
  } catch {
    if (valid() && !refresh) {
      close(s);
      if (!s.background) announce(s.id, '无法接手该页。请在普通网页上点扩展图标。');
    }
    return false;
  }
}
async function share(tab, mode) {
  const scope = siteScope(tab.url),
    id = tab.id;
  if (!scope || tab.incognito) return announce(id, '请在普通窗口的 HTTP 或 HTTPS 网页上使用。');
  const current = sessions.get(id);
  if (current && current.origin !== scope.origin) close(current);
  const s = sessions.get(id) || newSession(id, scope, 'fill');
  s.mode = Object.hasOwn(modes, mode) ? mode : 'fill';
  s.state = 'loading';
  const epoch = ++s.epoch;
  show(s);
  try {
    const [granted] = await Promise.all([hasGrant(scope), ensureHost()]);
    if (!online(s) || epoch !== s.epoch) return;
    setGrant(s, granted);
    issue = '';
    chrome.storage.session.remove('issue').catch(() => {});
    record(s, '已交接 · ' + title(s.mode));
    await attach(s);
  } catch (e) {
    if (online(s)) {
      close(s);
      announce(id, e.message);
    }
  }
}
async function toggle(tab) {
  const s = sessions.get(tab.id);
  if (s && s.state !== 'paused') return pause(s, '已暂停');
  return share(tab, s?.mode || (await chrome.storage.local.get('mode')).mode);
}
function route(s, ref) {
  if (typeof ref !== 'string') return {};
  const match = /^f(\d+):(.+)$/.exec(ref);
  return match ? { doc: s.frameById.get(Number(match[1])), ref: match[2] } : { doc: s.doc, ref };
}
function qualify(frameId, ref) {
  return frameId && ref ? 'f' + frameId + ':' + ref : ref;
}

async function inspect(s, op, args, epoch) {
  const local = op === 'localReview';
  const valid = () => online(s) && s.epoch === epoch && (local || s.state === 'active');
  if (!valid() || (s.state === 'active' && !(await attach(s, true)))) return interrupted();
  const reading = op === 'chrome_read';
  const result = reading
    ? { ok: true, mode: s.mode, controls: [], next: null, ...undoState(s) }
    : {
        ok: true,
        total: 0,
        required: 0,
        missing: 0,
        manualRequired: 0,
        invalid: 0,
        skipped: 0,
        disabled: 0,
        issues: [],
        frames: 0,
        scope: 'Visible controls in authorized frames. No server validation.',
      };
  const start = Number.isInteger(args.offset) ? Math.min(10000, Math.max(0, args.offset)) : 0;
  let offset = start,
    size = 0;
  for (const [doc, { frameId }] of s.docs) {
    if (!valid()) return interrupted();
    const r = await message(s, op, reading ? { ...args, offset } : args, doc);
    if (!valid() || !r?.ok) return r?.ok === false ? r : interrupted();
    if (reading) {
      offset = Math.max(0, offset - (r.skipped || 0));
      if (args.text === true) result.text = [result.text, r.text].filter(Boolean).join('\n').slice(0, 6000);
      for (const control of r.controls) {
        if (result.controls.length >= 100 || size >= 44000 || result.next !== null) {
          result.next = start + result.controls.length;
          break;
        }
        if (control.ref) control.ref = qualify(frameId, control.ref);
        size += JSON.stringify(control).length;
        result.controls.push(control);
      }
      if (r.next != null) result.next = start + result.controls.length;
    } else {
      for (const key of [
        'total',
        'required',
        'missing',
        'manualRequired',
        'invalid',
        'skipped',
        'disabled',
        'frames',
      ])
        result[key] += r[key] || 0;
      for (const issue of r.issues) {
        if (result.issues.length >= 100) break;
        if (issue.target) issue.target = qualify(frameId, issue.target);
        if (frameId) issue.frameId = frameId;
        result.issues.push(issue);
      }
    }
  }
  result.attachedFrames = s.docs.size - 1;
  if (!reading) {
    result.frames = Math.max(0, result.frames - result.attachedFrames);
    result.truncated = result.invalid + result.missing > result.issues.length;
  }
  return result;
}
async function waitFor(s, args, epoch) {
  if (![args.filter, args.text, args.goneText].some((x) => typeof x === 'string' && x.trim()))
    return error('请提供等待条件。');
  const start = Date.now(),
    timeout = Math.max(0, Math.min(10000, args.timeoutMs ?? 3000));
  do {
    if (!live(s, epoch) || !(await attach(s, true)) || !live(s, epoch)) return interrupted();
    const probes = await Promise.all(
      [...s.docs.keys()].map((doc) => message(s, 'chrome_wait_probe', args, doc)),
    );
    if (!live(s, epoch) || probes.some((r) => !r?.ok)) return interrupted();
    if (probes.some((r) => r.filter) && probes.some((r) => r.text) && probes.every((r) => r.goneText))
      return { ok: true, matched: true, elapsedMs: Date.now() - start };
    const left = timeout - (Date.now() - start);
    if (!(left > 0)) break;
    await sleep(Math.min(150, left));
  } while (live(s, epoch));
  return live(s, epoch) ? { ok: true, matched: false, timedOut: true } : interrupted();
}
const grantHint =
  '标签页已在后台打开，但无法接管。请在标签页管理中点“跨子域不断连”，或右键扩展图标授权本站。';
async function openBackground(s, t, url, epoch, link = false) {
  if (s.mode !== 'interact' || !(link ? sameSite(url, s) : allowed(url, s)))
    return error('仅可在授权范围内打开 HTTP 或 HTTPS 网页。');
  const created = await chrome.tabs.create({ url, active: false, windowId: t.windowId, openerTabId: s.id });
  if (link && !s.siteGranted) return { ok: true, opened: true, shared: false };
  const until = Date.now() + 10000;
  while (Date.now() < until && live(s, epoch)) {
    const tab = await chrome.tabs.get(created.id);
    if (!live(s, epoch)) return interrupted();
    if (tab.status === 'complete' && !tab.pendingUrl && tab.url !== 'about:blank') {
      if (tab.url && !allowed(tab.url, s)) return error('后台网页已离开授权范围，未接管。');
      if (sessions.has(tab.id)) return error('该后台页已单独交接。');
      const next = newSession(tab.id, siteScope(tab.url || url), s.mode, s.owner);
      next.background = true;
      setGrant(next, s.siteGranted);
      const attached = await attach(next);
      if (!live(s, epoch) || !attached) {
        close(next);
        return live(s, epoch) ? error(grantHint) : interrupted();
      }
      record(next, '已在后台交接 · ' + title(next.mode));
      return { ok: true, tab: next.token, code: next.token.slice(0, 6), origin: next.origin };
    }
    await sleep(100);
  }
  return live(s, epoch) ? error('后台标签页加载超时，未接管。') : interrupted();
}
async function navigate(s, { action, url }) {
  if (s.mode !== 'interact') return error('导航需要全权托管。');
  if (action === 'goto' && !allowed(url, s)) return error('目标网址不在授权范围内。');
  const actions = {
    goto: () => chrome.tabs.update(s.id, { url }),
    back: () => chrome.tabs.goBack(s.id),
    forward: () => chrome.tabs.goForward(s.id),
    reload: () => chrome.tabs.reload(s.id),
  };
  if (!Object.hasOwn(actions, action)) return error('未知导航操作。');
  const until = Date.now() + 10000;
  const ticket = {};
  s.navigation = ticket;
  const valid = () => online(s) && s.navigation === ticket && s.state !== 'paused';
  try {
    await actions[action]();
    while (valid() && Date.now() < until) {
      const tab = await chrome.tabs.get(s.id);
      if (!valid()) return interrupted();
      if (
        tab.status === 'complete' &&
        !tab.pendingUrl &&
        (ticket.updated || (action === 'goto' && tab.url === url))
      ) {
        if (!allowed(tab.url, s)) {
          close(s);
          return interrupted();
        }
        s.origin = activeOrigin(tab.url);
        if (await attach(s)) return { ok: true, origin: s.origin, state: s.state };
        if (!valid()) return interrupted();
      }
      await sleep(100);
    }
    return valid() ? error('导航超时，请稍后检查原页。') : interrupted();
  } finally {
    if (s.navigation === ticket) {
      s.navigation = null;
      if (online(s) && s.state === 'loading') {
        const tab = await chrome.tabs.get(s.id).catch(() => null);
        if (tab?.status === 'complete' && s.state === 'loading' && allowed(tab.url, s)) await attach(s);
      }
    }
  }
}
function overview() {
  return {
    ok: true,
    count: sessions.size,
    paused: all().filter((s) => s.state === 'paused').length,
    claimed: all().filter((s) => s.owner && s.state === 'active').length,
  };
}
async function undo(s, local = false) {
  const doc = s.undoFrameStack.at(-1);
  if (!doc) return error('没有可撤回的填写。');
  const epoch = s.epoch;
  const r = await message(s, local ? 'localUndo' : 'chrome_undo', {}, doc);
  if (!online(s) || epoch !== s.epoch) return interrupted();
  if (r.ok) s.undoFrameStack.pop();
  syncUndo(s, doc, r.undoDepth);
  return { ...r, ...undoState(s) };
}
async function perform(s, t, op, args, epoch) {
  if (op === 'chrome_read' || op === 'chrome_review') {
    const until = Date.now() + Math.max(0, Math.min(5000, args.waitMs || 0));
    while (true) {
      const result = await inspect(s, op, args, epoch);
      if (!result.ok || op !== 'chrome_read' || !args.filter || !(args.waitMs > 0) || result.controls.length)
        return result;
      if (Date.now() >= until) return { ...result, timedOut: true };
      await sleep(Math.min(150, until - Date.now()));
    }
  }
  if (op === 'chrome_wait') return waitFor(s, args, epoch);
  if (s.mode === 'view') return error('只读检查不允许此操作。');
  if (op === 'chrome_navigate') return navigate(s, args);
  if (op === 'chrome_open_tab') return openBackground(s, t, args.url, epoch);
  if (op === 'chrome_undo') return undo(s);
  let doc = s.doc;
  if (op === 'chrome_fill') {
    if (!Array.isArray(args.changes) || !args.changes.length || args.changes.length > 30)
      return error('一次可填 1 到 30 项。');
    const targets = args.changes.map((c) => route(s, c?.ref));
    doc = targets[0].doc;
    if (!doc || targets.some((x) => x.doc !== doc)) return error('每批只能填写同一文档的字段，请分批填写。');
    args = { ...args, changes: args.changes.map((c, i) => ({ ...c, ref: targets[i].ref })) };
  } else if (args.ref !== undefined || op === 'chrome_click') {
    const target = route(s, args.ref);
    doc = target.doc;
    args = { ...args, ref: target.ref };
  } else if (op === 'chrome_scroll' && args.frameId !== undefined) doc = s.frameById.get(args.frameId);
  if (!doc || !s.docs.has(doc)) return error('框架已变化，请重新读取。');
  if (
    op === 'chrome_press' &&
    !(
      ['ArrowUp', 'ArrowDown', 'ArrowLeft', 'ArrowRight', 'Escape', 'Tab', 'Space'].includes(args.key) ||
      (s.mode === 'interact' && ['Enter', 'Backspace'].includes(args.key))
    )
  )
    return error('该模式不允许此按键。');
  if (!live(s, epoch)) return interrupted();
  const result = await message(s, op, args, doc);
  if (!live(s, epoch) || !result) return interrupted();
  if (result.cursor) {
    if (doc !== s.doc) message(s, 'cursor', result.cursor).catch(() => {});
    delete result.cursor;
  }
  if (op === 'chrome_fill' && !result.preview && (result.ok || result.attempted?.length)) {
    s.undoFrameStack.push(doc);
    syncUndo(s, doc, result.undoDepth);
  }
  if ('canUndo' in result || op === 'chrome_fill') Object.assign(result, undoState(s));
  if (op === 'chrome_click' && result.ok && result.openInBackground) {
    const { openInBackground, ...click } = result;
    const opened = await openBackground(s, t, openInBackground, epoch, true);
    // Only chrome_open_tab has its tab token qualified by the native bridge.
    // A link reports its code so the caller can identify it in chrome_tabs.
    if (opened.tab) return { ...click, opened: true, shared: true, code: opened.code, origin: opened.origin };
    return { ...click, ...opened };
  }
  return result;
}
async function handle({ client, op, args = {} }) {
  if (!client) return error('无效连接。');
  if (op === 'local_status') return overview();
  if (op === 'local_pause') {
    for (const s of all()) if (s.state !== 'paused') pause(s, '已全局暂停');
    return overview();
  }
  if (op === 'local_resume') {
    await Promise.all(
      all()
        .filter((s) => s.state === 'paused' && s.globalPause)
        .map((s) => attach(s)),
    );
    return overview();
  }
  if (op === 'local_stop') {
    const count = sessions.size;
    for (const s of all()) close(s);
    return { ok: true, count };
  }
  if (op === 'chrome_tabs')
    return {
      ok: true,
      tabs: all()
        .filter((s) => !s.owner || s.owner === client)
        .map(visible),
    };
  const s = all().find((item) => item.token === args.tab);
  if (!s || (s.owner && s.owner !== client)) return error('标签页不可用或已交给另一个 AI。');
  if (op === 'chrome_release' && s.owner === client) {
    close(s);
    return { ok: true };
  }
  if (s.state !== 'active')
    return error(s.state === 'paused' ? '用户已接手，请等待用户恢复。' : '网页正在加载，请稍后再读。');
  if (s.busy) return error('上一个操作尚未完成。');
  if (
    ![
      'chrome_read',
      'chrome_review',
      'chrome_click',
      'chrome_fill',
      'chrome_scroll',
      'chrome_undo',
      'chrome_press',
      'chrome_navigate',
      'chrome_open_tab',
      'chrome_wait',
    ].includes(op)
  )
    return error('未知操作。');
  if (!s.owner && !['chrome_read', 'chrome_review'].includes(op)) return error('请先读取当前标签页。');
  if (!s.owner) {
    s.owner = client;
    record(s, 'AI 已连接');
  }
  const epoch = s.epoch;
  s.busy = true;
  try {
    const t = await chrome.tabs.get(s.id);
    if (!live(s, epoch) || t.pendingUrl || activeOrigin(t.url) !== s.origin) return interrupted();
    const result = await perform(s, t, op, args, epoch);
    if (op !== 'chrome_navigate' && !live(s, epoch)) return interrupted();
    if (
      ['chrome_fill', 'chrome_undo', 'chrome_click', 'chrome_press'].includes(op) &&
      !result.preview &&
      (result.ok || result.attempted)
    )
      s.edits = (s.edits || 0) + 1;
    if (result.ok && op === 'chrome_review')
      record(s, '检查表单 · 缺 ' + result.missing + ' 项，异常 ' + result.invalid + ' 项');
    if (result.attempted) record(s, '页面有变化，请核对已尝试的 ' + result.attempted.length + ' 项');
    else if (result.ok && !result.preview && result.fields)
      record(s, (op === 'chrome_undo' ? '撤回' : '填写') + ' · ' + result.fields.join('、').slice(0, 110));
    else if (result.ok && op === 'chrome_click') record(s, '点击 · ' + (result.clicked || '控件'));
    return result;
  } catch {
    return error('页面未确认操作结果，请先检查原页，勿自动重试。');
  } finally {
    s.busy = false;
  }
}
function removed(id) {
  const s = sessions.get(id);
  if (s) close(s);
}
chrome.tabs.onRemoved.addListener(removed);
chrome.tabs.onReplaced.addListener((_, id) => removed(id));
chrome.tabs.onUpdated.addListener((id, change, tab) => {
  const s = sessions.get(id);
  if (!s || (!change.url && !change.status && !change.discarded)) return;
  const url = change.url || tab.url;
  if (change.discarded || !allowed(url, s)) return close(s);
  const origin = activeOrigin(url);
  if (s.navigation) s.navigation.updated = true;
  if (change.status === 'loading' || change.url || origin !== s.origin) {
    s.origin = origin;
    s.epoch++;
    if (s.state === 'paused') return;
    s.state = 'loading';
    show(s);
  }
  if (
    !s.navigation &&
    (change.status || tab.status) === 'complete' &&
    s.state === 'loading' &&
    port &&
    !connecting
  )
    attach(s);
});

async function manage(req) {
  if (req.type === 'status') {
    const mode = (await chrome.storage.local.get('mode')).mode || 'fill';
    return {
      ok: true,
      connected: !!port && !connecting,
      mode,
      issue: issue || (await chrome.storage.session.get('issue')).issue || '',
      tabs: all().map((s) => ({
        ...visible(s),
        pattern: siteScope(s.origin).pattern,
        revision: revision(s),
        log: s.log,
      })),
    };
  }
  if (req.type === 'default' && Object.hasOwn(modes, req.mode)) {
    await chrome.storage.local.set({ mode: req.mode });
    return { ok: true };
  }
  if (req.type === 'check') {
    try {
      await ensureHost();
      issue = '';
      await chrome.storage.session.remove('issue');
      if (!sessions.size && port) {
        const p = port;
        port = null;
        p.disconnect();
      }
      return { ok: true };
    } catch (e) {
      return error(e.message);
    }
  }
  if (req.type === 'pauseAll') {
    for (const s of all()) if (s.state !== 'paused') pause(s, '全部暂停');
    return { ok: true };
  }
  if (req.type === 'stopAll') {
    for (const s of all()) close(s);
    return { ok: true };
  }
  const s = all().find((s) => s.token === req.tab);
  if (!s) return error('交接已结束。');
  if (req.type === 'grantSite') return grantSite(siteScope(s.origin));
  if (req.type === 'review') {
    if (s.busy || s.state === 'loading') return error('正在处理，请稍后再试。');
    const at = revision(s);
    const r = await inspect(s, 'localReview', {}, s.epoch);
    if (!online(s) || s.busy || at !== revision(s)) return error('页面已变化，请重新检查。');
    return { ...r, revision: at };
  }
  if (req.type === 'locate') {
    if (s.busy || s.state === 'loading') return error('正在处理，请稍后再试。');
    if (s.state !== 'paused') pause(s, '你在检查问题，已暂停 AI');
    const epoch = s.epoch;
    const { doc, ref } = route(s, req.target);
    if (!doc) return error('字段已改变，请重新检查表单。');
    const result = await message(s, 'localLocate', { target: ref }, doc);
    if (!result?.ok) return result || error('找不到该字段，请重新检查。');
    const tab = await chrome.tabs.get(s.id);
    if (
      !online(s) ||
      s.epoch !== epoch ||
      s.state !== 'paused' ||
      tab.pendingUrl ||
      activeOrigin(tab.url) !== s.origin
    )
      return error('原页面已变化，请重新检查。');
    return { ok: true };
  }
  if (req.type === 'mode' && Object.hasOwn(modes, req.mode)) {
    if (s.busy || s.state === 'loading') return error('操作进行中。');
    const wasPaused = s.state === 'paused';
    s.mode = req.mode;
    record(s, '模式已切换 · ' + title(s.mode));
    if (!wasPaused) {
      if (!(await attach(s))) return interrupted();
    } else {
      broadcast(s, 'pause');
      show(s);
    }
    return { ok: true };
  }
  if (req.type === 'stop') close(s);
  else if (req.type === 'pause') pause(s, '已交还给你');
  else if (req.type === 'resume') {
    if (s.state !== 'paused' || !(await attach(s))) return interrupted();
  } else if (req.type === 'undo') {
    if (s.busy) return error('操作进行中。');
    pause(s, '撤回前已暂停 AI');
    const r = await undo(s, true);
    if (r.ok) record(s, '你撤回了上次填写');
    return r;
  } else return error('未知操作。');
  return { ok: true };
}
chrome.runtime.onMessage.addListener((req, sender, reply) => {
  if (sender.id !== chrome.runtime.id) return;
  if (sender.url !== dashboard) {
    const s = sessions.get(sender.tab?.id);
    if (!s || s.token !== req.session || !s.docs.has(sender.documentId)) return;
    if (req.type === 'human') {
      pause(s, '检测到你的操作，已暂停 AI');
      reply({ ok: true });
      return;
    }
    const actions = {
      pauseFromPage: 'pause',
      resumeFromPage: 'resume',
      modeFromPage: 'mode',
      stopFromPage: 'stop',
    };
    if (sender.documentId !== s.doc || !Object.hasOwn(actions, req.type)) return;
    req = { type: actions[req.type], tab: s.token, mode: req.mode };
  }
  manage(req).then(reply, () => reply(error('请回到原标签页查看状态。')));
  return true;
});
chrome.action.onClicked.addListener(toggle);
chrome.runtime.onInstalled.addListener(async () => {
  // Check the bridge once without granting any site. No tab is opened.
  const selfCheck = manage({ type: 'check' }).catch(() => error('未找到本机助手。'));
  await chrome.contextMenus.removeAll();
  for (const [id, label] of [
    ['view', '只读检查'],
    ['fill', '智能填表'],
    ['interact', '全权托管'],
    ['grantSite', '授权本站跨子域持续接管'],
    ['undo', '暂停并撤回上次填写'],
    ['stop', '结束当前页交接'],
    ['dashboard', '标签页管理与设置'],
  ]) {
    chrome.contextMenus.create({ id, title: label, contexts: ['action'] });
  }
  const r = await selfCheck;
  if (!r.ok && !sessions.size) {
    issue = r.error;
    await chrome.storage.session.set({ issue });
  }
});
chrome.contextMenus.onClicked.addListener(async (info, tab) => {
  const type = info.menuItemId;
  if (type === 'dashboard') return chrome.runtime.openOptionsPage();
  if (!tab) return;
  if (type === 'grantSite') {
    const result = await grantSite(siteScope(tab.url), true).catch(() => error('无法申请本站权限。'));
    if (!result.ok) announce(tab.id, result.error);
    return;
  }
  if (Object.hasOwn(modes, type)) return share(tab, type);
  const s = sessions.get(tab.id);
  if (s) {
    const res = await manage({ type, tab: s.token }).catch(() => error('请检查原页。'));
    if (!res.ok) announce(s.id, res.error);
  }
});
