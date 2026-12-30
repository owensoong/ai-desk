const byId = (id) => document.getElementById(id);
const send = (type, data = {}) => chrome.runtime.sendMessage({ type, ...data });
let last = '',
  notice,
  checking = false,
  revision = 0;
function flash(text) {
  const el = byId('toast');
  clearTimeout(notice);
  el.textContent = text;
  el.hidden = false;
  notice = setTimeout(() => {
    el.hidden = true;
  }, 3600);
}
function connection(good, label) {
  byId('led').className = 'led ' + (good ? 'good' : 'bad');
  byId('health').textContent = label;
}
async function copyFor(code) {
  const message =
    '请帮我检查我交给 AI Desk 的网页' +
    (code ? '（编号 ' + code + '）' : '') +
    '，列出漏填项和需要我手动填写的敏感项，先补齐其余内容，提交前停下给我核对。';
  try {
    await navigator.clipboard.writeText(message);
    flash('已复制，发给连接了 AI Desk 的 AI 即可');
  } catch {
    flash(message);
  }
}
function showReport(card, report) {
  if (!card || card.dataset.revision !== report.revision) return;
  card.report = report;
  const output = card.querySelector('.report');
  const words = {
    missing: '必填未填',
    manual_required: '敏感项需本人填写',
    format: '格式不符',
    range: '数值超限',
    length: '长度不符',
    invalid: '需核对',
  };
  const summary = document.createElement('strong');
  summary.textContent =
    '已查 ' +
    report.total +
    ' 项 · 缺 ' +
    report.missing +
    ' 项 · 异常 ' +
    report.invalid +
    ' 项' +
    (report.manualRequired ? ' · 其中 ' + report.manualRequired + ' 项需本人填写' : '');
  output.replaceChildren(summary);
  for (const issue of report.issues) {
    const row = document.createElement('div');
    const label = document.createElement('bdi');
    label.textContent = issue.label;
    row.className = 'finding';
    const info = document.createElement('span');
    info.append(label, ' · ' + words[issue.reason]);
    if (issue.manualOnly || !issue.target) {
      row.classList.add('manual');
      row.append(info);
      output.append(row);
      continue;
    }
    const go = document.createElement('button');
    go.type = 'button';
    go.className = 'locate';
    go.textContent = '定位';
    go.title = '暂停 AI，在原页标出这个字段';
    go.setAttribute('aria-label', '暂停并定位 ' + issue.label);
    go.onclick = async () => {
      go.disabled = true;
      try {
        const r = await send('locate', { tab: card.dataset.key, target: issue.target });
        if (!r.ok) flash(r.error);
        else flash('AI 已暂停，已在原标签页标出该字段');
        await refresh();
      } catch {
        flash('请返回原页查看。');
      } finally {
        go.disabled = false;
      }
    };
    row.append(info, go);
    output.append(row);
  }
  const foot = document.createElement('small');
  foot.textContent =
    (report.truncated ? '仅列出前 100 条。' : '') +
    (report.frames ? '未检查 ' + report.frames + ' 个内嵌框架。' : '') +
    (report.issues.length ? '点定位会暂停 AI。' : '') +
    '仅检查已授权页面和框架中的可见控件。未向网站提交，修改后请重新检查。';
  output.append(foot);
  output.hidden = false;
}
async function check() {
  if (checking) return;
  checking = true;
  try {
    const r = await send('check');
    connection(r.ok, r.ok ? '本机助手可用' : '连接失败 · 重试');
    if (!r.ok) flash(r.error);
  } catch {
    connection(false, '请重新加载此页');
  } finally {
    checking = false;
  }
}
function makeCard(t) {
  const card = byId('card').content.firstElementChild.cloneNode(true);
  card.querySelector('h3').textContent = t.origin;
  card.querySelector('.state').textContent = {
    active: t.claimed ? 'AI 已连接' : '等待 AI',
    paused: 'AI 已暂停',
    loading: '换页中',
  }[t.state];
  card.dataset.state = t.state;
  card.querySelector('.code').textContent = '编号 ' + t.code;
  card.querySelector('.copy-tab').onclick = () => copyFor(t.code);
  const picker = card.querySelector('[data-mode]');
  picker.value = t.mode;
  picker.disabled = t.state === 'loading';
  picker.onchange = async () => {
    picker.disabled = true;
    try {
      const result = await send('mode', { tab: t.tab, mode: picker.value });
      if (!result.ok) {
        picker.value = t.mode;
        flash(result.error);
      } else flash(t.state === 'paused' ? '已切换模式，仍保持暂停' : '已切换当前页模式');
      await refresh();
    } catch {
      picker.value = t.mode;
      flash('请重新加载此页。');
    } finally {
      picker.disabled = false;
    }
  };
  for (const button of card.querySelectorAll('[data-op]')) {
    const op = button.dataset.op;
    if (op === 'grantSite') {
      button.hidden = t.siteGranted;
      button.title = '允许在 ' + t.site + ' 的同协议子域间继续交接，并接管本站后台新标签页';
      card.querySelector('.granted').hidden = !t.siteGranted;
    }
    if (op === 'undo') {
      button.hidden = !t.canUndo;
      button.textContent = '撤回填写' + (t.undoDepth ? '（余 ' + t.undoDepth + ' 批）' : '');
    }
    if (op === 'review' && t.state === 'loading') button.disabled = true;
    if (op === 'pause' && t.state === 'paused') {
      button.dataset.op = 'resume';
      button.textContent = '继续交接';
    }
    button.onclick = async () => {
      button.disabled = true;
      try {
        if (op === 'grantSite') {
          const granted = await chrome.permissions.request({ origins: [t.pattern] }).catch(() => false);
          if (!granted) return flash('未获得本站权限，仍仅接管当前来源');
        }
        const r = await send(button.dataset.op, { tab: t.tab });
        if (!r.ok) flash(r.error);
        else if (op === 'undo') flash('已撤回，AI 保持暂停');
        await refresh();
        if (r.ok && op === 'review') {
          const live = [...byId('list').children].find((c) => c.dataset.key === t.tab);
          showReport(live, r);
        }
      } catch {
        flash('请重新加载此页。');
      } finally {
        button.disabled = false;
      }
    };
  }
  for (const event of t.log) {
    const item = document.createElement('li'),
      time = document.createElement('time');
    time.textContent = new Date(event.time).toLocaleTimeString('zh-CN', { hour12: false });
    item.append(time, document.createTextNode(event.message));
    card.querySelector('ol').append(item);
  }
  return card;
}
async function refresh() {
  const stamp = ++revision;
  const state = await send('status');
  if (stamp !== revision) return;
  if (state.connected) connection(true, '本机助手可用');
  if (JSON.stringify(state) === last) return;
  last = JSON.stringify(state);
  const { tabs, mode, issue } = state;
  byId('count').textContent = tabs.length;
  byId('empty').hidden = tabs.length > 0;
  byId('stopAll').hidden = tabs.length === 0;
  byId('pauseAll').hidden = !tabs.some((t) => t.state !== 'paused');
  byId('issue').hidden = !issue;
  byId('issue').textContent = issue;
  for (const radio of document.querySelectorAll('input[name=mode]')) radio.checked = radio.value === mode;
  const list = byId('list');
  const existing = new Map([...list.children].map((card) => [card.dataset.key, card]));
  const keys = new Set(tabs.map((t) => t.tab));
  for (const [key, el] of existing) if (!keys.has(key)) el.remove();
  for (const tab of tabs) {
    const previous = existing.get(tab.tab);
    const signature = JSON.stringify(tab);
    if (previous?.signature === signature) continue;
    const fresh = makeCard(tab);
    fresh.dataset.key = tab.tab;
    fresh.dataset.revision = tab.revision;
    if (previous?.report) showReport(fresh, previous.report);
    fresh.signature = signature;
    if (previous) previous.replaceWith(fresh);
    else list.append(fresh);
  }
}
byId('version').textContent = 'v' + chrome.runtime.getManifest().version;
byId('check').onclick = check;
byId('stopAll').onclick = async () => {
  await send('stopAll');
  await refresh();
};
byId('pauseAll').onclick = async () => {
  await send('pauseAll');
  await refresh();
};
byId('copy').onclick = () => copyFor();
for (const radio of document.querySelectorAll('input[name=mode]'))
  radio.onchange = async () => {
    if (radio.checked) {
      await send('default', { mode: radio.value });
      flash('已保存，新交接的标签页会用这个模式');
      await refresh();
    }
  };
chrome.commands.getAll().then((commands) => {
  byId('keys').textContent =
    commands.find((x) => x.name === '_execute_action')?.shortcut || '在扩展快捷键中设置';
});
refresh();
check();
setInterval(() => {
  if (!document.hidden) refresh().catch(() => connection(false, '重新加载此页'));
}, 1000);
document.addEventListener('visibilitychange', () => {
  if (!document.hidden) refresh();
});
