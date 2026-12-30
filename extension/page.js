// Isolated world, one instance per authorized document. Never receives executable code or selectors from MCP.
(() => {
  if (!/^https?:$/.test(location.protocol)) return null;
  if (globalThis.__aiDeskInstalled) return location.origin;
  globalThis.__aiDeskInstalled = true;
  let session = null,
    paused = true,
    mode = 'fill',
    refs = new Map(),
    reviewTargets = new Map(),
    undoStack = [];
  const isTop = self === top;
  let leaseEpoch = 0;
  let hudHost,
    hud,
    lastAction = '',
    cursorUpdate,
    site;
  function unmount() {
    hudHost?.remove();
    hudHost = hud = cursorUpdate = null;
    lastAction = '';
  }
  function renderHud() {
    if (!isTop || !session) return;
    if (!hudHost?.isConnected) {
      hudHost = document.createElement('ai-desk-hud');
      hudHost.setAttribute('data-aidesk-hud', '1');
      hudHost.setAttribute('aria-hidden', 'true');
      const shadow = hudHost.attachShadow({ mode: 'closed' });
      const sheet = new CSSStyleSheet();
      sheet.replaceSync(`
        :host{all:initial!important;position:fixed!important;inset:0!important;z-index:2147483647!important;pointer-events:none!important;user-select:none!important;contain:layout style!important}
        .desk{--ink:#2563eb;font:600 12px/1.4 system-ui,sans-serif;color:var(--ink);direction:ltr}
        .paused{--ink:#b45309}
        .cursor{position:absolute;left:0;top:0;pointer-events:none;transform:translate3d(-80px,-80px,0);transition:transform 180ms cubic-bezier(0.22,1,0.36,1);filter:drop-shadow(0 1px 2px #0f172a40)}
        svg{display:block;width:24px;height:28px;fill:currentColor;stroke:white;stroke-width:1.6;stroke-linejoin:round}
        .tag{position:absolute;left:17px;top:19px;color:white;background:var(--ink);border-radius:4px;padding:1px 5px;font-size:10px}
        .ring{position:absolute;left:-10px;top:-10px;width:20px;height:20px;border:2px solid currentColor;border-radius:50%;opacity:0}
        .pill{position:absolute;right:16px;bottom:16px;display:flex;align-items:center;gap:6px;max-width:calc(100vw - 54px);padding:5px 6px 5px 12px;background:white;border:1px solid #dbe3ef;border-radius:24px;box-shadow:0 4px 22px #0f172a26;pointer-events:auto;white-space:nowrap}
        .pill:before{content:"";flex:none;width:7px;height:7px;background:currentColor;border-radius:50%}
        .label{overflow:hidden;text-overflow:ellipsis;max-width:190px;margin-right:3px}
        .control{cursor:pointer;color:#243753;background:#eff4fc;border-radius:16px;padding:5px 8px}
        .control:hover{background:#dce8ff}
        .end{font-size:17px;line-height:18px;color:#9d3025;background:transparent}
        @media(prefers-reduced-motion:reduce){.cursor{transition:none}}
      `);
      shadow.adoptedStyleSheets = [sheet];
      function node(parent, cls, text = '') {
        const el = document.createElement('span');
        el.className = cls;
        el.textContent = text;
        parent.append(el);
        return el;
      }
      const desk = node(shadow, 'desk'),
        cursor = node(desk, 'cursor'),
        ring = node(cursor, 'ring');
      const ns = 'http://www.w3.org/2000/svg';
      const svg = document.createElementNS(ns, 'svg'),
        path = document.createElementNS(ns, 'path');
      svg.setAttribute('viewBox', '0 0 24 28');
      path.setAttribute('d', 'M2 2 L21 15 L12 16 L8 25 Z');
      svg.append(path);
      cursor.append(svg);
      node(cursor, 'tag', 'AI');
      const pill = node(desk, 'pill'),
        label = node(pill, 'label');
      pill.addEventListener('mousedown', (event) => event.preventDefault());
      function control(text, action, title = text) {
        const button = node(pill, 'control', text);
        button.setAttribute('role', 'button');
        button.title = title;
        button.addEventListener('click', (event) => {
          if (!event.isTrusted) return;
          event.stopPropagation();
          chrome.runtime.sendMessage({ type: action(), session, mode: 'interact' }).catch(() => {});
        });
        return button;
      }
      const toggle = control('', () => (paused ? 'resumeFromPage' : 'pauseFromPage'));
      const upgrade = control('切全权', () => 'modeFromPage', '切换为全权托管，允许改写和提交');
      control('×', () => 'stopFromPage', '结束交接').classList.add('end');
      hud = {
        desk,
        label,
        toggle,
        upgrade,
        ring,
        position: sheet.cssRules[sheet.insertRule('.cursor {}', sheet.cssRules.length)].style,
      };
      document.documentElement.append(hudHost);
    }
    hud.desk.className = paused ? 'desk paused' : 'desk';
    hud.label.textContent =
      'AI ' +
      (paused ? '已暂停' : { fill: '智能填表', view: '只读检查', interact: '全权托管' }[mode]) +
      (lastAction ? ' · ' + lastAction : '');
    hud.toggle.textContent = hud.toggle.title = paused ? '继续' : '暂停';
    hud.upgrade.hidden = mode === 'interact';
  }
  function displayCursor({ x, y, action }) {
    lastAction = clean(action, 16);
    renderHud();
    if (!hud || !Number.isFinite(x) || !Number.isFinite(y)) return;
    x = Math.max(0, Math.min(innerWidth - 42, x));
    y = Math.max(0, Math.min(innerHeight - 36, y));
    hud.position.transform = 'translate3d(' + x + 'px,' + y + 'px,0)';
    hud.ring.animate(
      [
        { opacity: 0.5, transform: 'scale(.4)' },
        { opacity: 0, transform: 'scale(1.9)' },
      ],
      { duration: 450 },
    );
  }
  function moveCursor(el, action) {
    try {
      const r = el.getBoundingClientRect();
      let x = r.left + r.width / 2,
        y = r.top + r.height / 2;
      if (isTop) return displayCursor({ x, y, action });
      cursorUpdate = { action };
      for (let w = window; w !== top; w = w.parent) {
        const frame = w.frameElement;
        if (!frame) return;
        const rect = frame.getBoundingClientRect();
        x += rect.left + frame.clientLeft;
        y += rect.top + frame.clientTop;
      }
      cursorUpdate = { x, y, action };
    } catch {} // A cross-origin child can still report the action label.
  }
  const undoState = () => ({ canUndo: undoStack.length > 0, undoDepth: undoStack.length });
  const editable = new Set([
    'text',
    'email',
    'url',
    'number',
    'tel',
    'search',
    'date',
    'time',
    'month',
    'week',
    'datetime-local',
    'textarea',
    'select-one',
  ]);
  const widgets =
    'select,input[type=checkbox],input[type=radio],summary,.tea-dropdown__header,.tea-select__value,.tea-list__item,.el-select__wrapper,.el-select-dropdown__item,.ant-select-selector,.ant-select-item,.ant-select-item-option,[role="combobox"],[role="option"],[role="listbox"],[role="checkbox"],[role="radio"],[role="switch"],[role="tab"],[aria-haspopup="listbox"]';
  const richSelector = '[contenteditable]:not([contenteditable="false"]),[role="textbox"]';
  const fieldSelector =
    'input,textarea,button,a[href],[role="button"],[role="menuitem"],[aria-haspopup],' +
    widgets +
    ',' +
    richSelector;
  const forbidden =
    'input[type=hidden],input[type=file],[data-private],[data-sensitive],[inert],[aria-hidden=true],[hidden],[data-aidesk-hud]';
  const noText =
    forbidden + ',script,style,textarea,select,input,noscript,template,[contenteditable],[role="textbox"]';
  const isRich = (el) => el.isContentEditable && !el.parentElement?.isContentEditable;
  const secret =
    /password|passwd|passcode|one.time|otp\b|token\b|secret|(?:api|private)[-_ ]?key|cvv|cc-(?:number|csc)|credit.card|card.number|captcha|(?:national|identity|government)[-_ ]?id|id[-_ ]?(?:card|number)|passport|身份证|证件号|护照号|银行卡|卡号|安全码|验证码|口令|密码|密钥|私钥|令牌|校验码/i;
  const destructive =
    /提交|支付|付款|购买|删除|移除|注销|清空|发布|发送|submit|pay|purchase|delete|remove|checkout/i;
  const clean = (s, max = 96) =>
    String(s ?? '')
      .replace(/\s+/g, ' ')
      .trim()
      .slice(0, max);
  function redactValue(value) {
    return /-----BEGIN [^-]+-----|\bBearer\s+\S+|\beyJ[\w-]*\.[\w-]+\.[\w-]*|\b[\w-]{4,}\.[\w-]{4,}\.[\w-]{4,}|(?:sk-|AKIA|ghp_|gho_)[a-z0-9_-]+|(?:\d[ -]?){13,19}|\d{17}[\dx]/i.test(
      value,
    )
      ? '[REDACTED]'
      : value;
  }
  const fail = (error, extra = {}) => ({ ok: false, error, ...extra });
  const changed = () => fail('页面或字段已变化，请先重新读取。');
  const uuid = () =>
    Array.from(crypto.getRandomValues(new Uint32Array(3)), (x) => x.toString(16).padStart(8, '0')).join('');
  function protect(event) {
    if (!event.isTrusted || !session || paused || event.composedPath().includes(hudHost)) return;
    if (event.type === 'keydown' && ['Alt', 'AltGraph', 'Shift', 'Control', 'Meta'].includes(event.key))
      return;
    paused = true;
    refs.clear();
    renderHud();
    chrome.runtime.sendMessage({ type: 'human', session }).catch(() => {});
  }
  for (const event of [
    'pointerdown',
    'keydown',
    'beforeinput',
    'compositionstart',
    'paste',
    'drop',
    'touchstart',
  ])
    window.addEventListener(event, protect, { capture: true, passive: true });
  function stop() {
    paused = true;
    session = null;
    reviewTargets.clear();
    refs.clear();
    undoStack.length = 0;
    unmount();
  }
  window.addEventListener('pagehide', stop);
  function visible(el) {
    if (!el.isConnected || el.closest(forbidden) || !el.getClientRects().length) return false;
    if (
      el.checkVisibility &&
      !el.checkVisibility({
        opacityProperty: true,
        visibilityProperty: true,
        checkOpacity: true,
        checkVisibilityCSS: true,
      })
    )
      return false;
    const rect = el.getBoundingClientRect();
    return rect.width >= 1 && rect.height >= 1;
  }
  function humanText(el) {
    if (!el) return '';
    const walker = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
    let text = '',
      n,
      left = 500;
    while (left-- && (n = walker.nextNode()) && text.length < 180) {
      const parent = n.parentElement;
      if (
        parent &&
        !parent.closest(noText) &&
        parent.getClientRects().length &&
        getComputedStyle(parent).webkitTextSecurity === 'none'
      )
        text += ' ' + n.nodeValue;
    }
    return clean(text);
  }
  // Many enterprise UIs place the caption in a sibling table cell instead of
  // using <label>. Restrict guesses to the field's own row.
  const rowSelector = '.tea-form__item,.el-form-item,.ant-form-item,.form-group,[data-field],tr';
  function caption(el) {
    const row = el.closest(rowSelector);
    if (!row) return '';
    const candidate = row.querySelector(
      '.tea-form__label,.el-form-item__label,.ant-form-item-label,.control-label,[data-field-label],th',
    );
    return candidate?.closest(rowSelector) === row ? humanText(candidate) : '';
  }
  function label(el) {
    const labelled = (el.getAttribute('aria-labelledby') || '')
      .split(/\s+/)
      .slice(0, 6)
      .map((id) => id && humanText(document.getElementById(id)))
      .join(' ')
      .trim();
    const accessible = el.getAttribute('aria-label') || labelled;
    if (isRich(el) || (el.matches('[role="textbox"]') && !el.matches('input,textarea')))
      return clean(
        accessible ||
          caption(el) ||
          el.getAttribute('data-placeholder') ||
          el.getAttribute('placeholder') ||
          el.title ||
          el.getAttribute('name') ||
          el.id ||
          '富文本编辑区',
      );
    return clean(
      accessible ||
        humanText(el.labels?.[0]) ||
        (el.matches('button,a,summary,[role],' + widgets) && humanText(el)) ||
        (el.matches('input[type=submit],input[type=button]') && el.value) ||
        caption(el) ||
        el.placeholder ||
        el.title ||
        el.name ||
        el.id ||
        '',
    );
  }
  function kind(el) {
    return isRich(el) ? 'contenteditable' : el.getAttribute('role') || el.type || el.localName;
  }
  function blocked(el, title) {
    return (
      !!el.closest(forbidden) ||
      el.matches('input[type=password]') ||
      getComputedStyle(el).webkitTextSecurity !== 'none' ||
      secret.test(
        [
          title,
          caption(el),
          el.name,
          el.id,
          el.placeholder,
          el.autocomplete,
          el.getAttribute('aria-label'),
          el.getAttribute('data-placeholder'),
          el.title,
        ].join(' '),
      )
    );
  }
  function disabled(el) {
    return (
      el.matches(':disabled,[aria-readonly=true]') || !!el.closest('[aria-disabled=true]') || el.readOnly
    );
  }
  function valueOf(el) {
    if (isRich(el)) return el.textContent;
    if (el.matches('select')) return [el.selectedIndex, el.value];
    if (el.matches('input[type=checkbox],input[type=radio]')) return el.checked;
    if (el.matches('input,textarea')) return el.value;
    return [el.getAttribute('aria-checked'), el.getAttribute('href')];
  }
  function empty(el) {
    if (isRich(el))
      return !el.textContent && !el.querySelector('img,video,audio,iframe,object,[contenteditable=false]');
    if (el.matches('input[type=radio],input[type=checkbox]')) return !el.checked;
    if (el.matches('input,textarea'))
      return el.textLength === undefined ? el.value === '' : el.textLength === 0;
    if (el.matches('select')) return el.selectedIndex === -1 || el.value === '';
    return !el.hasChildNodes();
  }
  function requiredField(el) {
    return !!(
      el.required ||
      el.getAttribute('aria-required') === 'true' ||
      ((isRich(el) || el.matches('input,select,textarea,[role=combobox],[role=checkbox]')) &&
        rowFlag(el, 'required'))
    );
  }
  function rowFlag(el, flag) {
    const row = el.closest(rowSelector);
    if (!row) return false;
    // A single error on a range or grouped row must not turn every control
    // in that row into a missing or invalid field.
    if (row.querySelectorAll('input:not([type=hidden]),select,textarea').length > 1) return false;
    if (flag === 'required') {
      if (row.matches('.tea-form__item--required,.is-required,[data-required=true]')) return true;
      return !!row.querySelector('.ant-form-item-required,.tea-form__label--required');
    }
    return row.matches('.tea-form__item--error,.is-error,.ant-form-item-has-error');
  }
  function describe(el) {
    if (
      !visible(el) ||
      (el.isContentEditable && !isRich(el)) ||
      (el.matches(richSelector) && !isRich(el) && !el.matches('input,textarea'))
    )
      return;
    const title = label(el);
    if (blocked(el, title)) {
      if (!isRich(el) && !el.matches('input,textarea,select,[role=combobox],[role=checkbox]')) return;
      return {
        label: title,
        type: kind(el),
        sensitive: true,
        manualOnly: true,
        writable: false,
        empty: empty(el),
      };
    }
    const type = kind(el),
      writable =
        (isRich(el) || (editable.has(el.type) && el.matches('input,textarea,select'))) &&
        !el.matches('[contenteditable=false]') &&
        !disabled(el);
    const info = { label: title, type, writable: !!writable };
    if (isRich(el) || editable.has(el.type)) info.empty = empty(el);
    if (el.hasAttribute('aria-expanded')) info.expanded = el.getAttribute('aria-expanded') === 'true';
    if (requiredField(el)) info.required = true;
    if (el.maxLength > 0) info.maxLength = el.maxLength;
    if (el.matches('select'))
      info.options = Array.from(el.options)
        .filter((o) => !o.disabled)
        .slice(0, 60)
        .map((o) => clean(o.label));
    if (el.matches('[type=checkbox],[type=radio]')) info.checked = el.checked;
    if (disabled(el)) info.disabled = true;
    return info;
  }
  function occurrence(el) {
    const info = describe(el);
    if (!info || info.sensitive) return null;
    return JSON.stringify([
      info,
      el.getAttribute('target'),
      el.getAttribute('formtarget'),
      document.querySelector('base[target]')?.getAttribute('target'),
      el.name,
      el.id,
      el.getAttribute('formaction'),
      el.getAttribute('aria-invalid'),
      el.validity?.valid,
      rowFlag(el, 'invalid'),
      el.form?.action,
      valueOf(el),
    ]);
  }
  function current(item) {
    return (
      item &&
      item.sig &&
      location.href === item.href &&
      item.el.isConnected &&
      item.sig === occurrence(item.el)
    );
  }
  // Inspect native constraints without checkValidity/reportValidity. Those
  // methods dispatch events and may trigger website code or steal focus.
  function review(local = false) {
    if (local) reviewTargets.clear();
    const issues = [];
    const radioGroups = new Set();
    const forms = new Map();
    let total = 0,
      required = 0,
      manualRequired = 0,
      missing = 0,
      invalid = 0,
      skipped = 0,
      disabledCount = 0;
    const fields = document.querySelectorAll(
      'input,textarea,select,[role="combobox"],[role="checkbox"],' + richSelector,
    );
    for (const el of fields) {
      if (
        !visible(el) ||
        el.matches('input[type=button],input[type=reset],input[type=submit],input[type=image]')
      )
        continue;
      const info = describe(el);
      if (!info) {
        skipped++;
        continue;
      }
      if (disabled(el)) {
        disabledCount++;
        continue;
      }
      if (el.type === 'radio' && el.name) {
        if (!forms.has(el.form)) forms.set(el.form, forms.size);
        const key = forms.get(el.form) + '/' + el.name;
        if (radioGroups.has(key)) continue;
        radioGroups.add(key);
      }
      total++;
      const validity = el.validity;
      const emptyChoice = info.sensitive
        ? info.empty
        : el.matches('input[type=checkbox]')
          ? !el.checked
          : el.getAttribute('role') === 'checkbox'
            ? el.getAttribute('aria-checked') !== 'true'
            : el.getAttribute('role') === 'combobox' && !el.matches('input,select')
              ? !el.getAttribute('aria-valuetext') &&
                (!clean(el.textContent) || clean(el.textContent) === el.getAttribute('aria-placeholder'))
              : info.empty === true || (el.matches('select') && el.selectedIndex === -1);
      const needs = !!(requiredField(el) || validity?.valueMissing);
      if (needs) required++;
      const absent = !!validity?.valueMissing || (needs && emptyChoice);
      let reason = '';
      if (absent) {
        missing++;
        reason = info.manualOnly ? 'manual_required' : 'missing';
        if (info.manualOnly) manualRequired++;
      } else if (
        el.getAttribute('aria-invalid') === 'true' ||
        rowFlag(el, 'invalid') ||
        (el.willValidate && !validity.valid)
      ) {
        invalid++;
        reason =
          validity?.typeMismatch || validity?.patternMismatch
            ? 'format'
            : validity?.rangeUnderflow || validity?.rangeOverflow || validity?.stepMismatch
              ? 'range'
              : validity?.tooLong || validity?.tooShort
                ? 'length'
                : 'invalid';
      }
      if (reason && issues.length < 100) {
        const issue = { label: info.label || '#' + total, type: info.type, reason };
        // Navigation handles only go to the extension page. They are separate
        // from the AI's read references, and never select by text or index.
        if (info.manualOnly) issue.manualOnly = true;
        if (local && !info.manualOnly) {
          issue.target = uuid();
          reviewTargets.set(issue.target, { el, href: location.href, sig: occurrence(el) });
        }
        issues.push(issue);
      }
    }
    return {
      ok: true,
      total,
      required,
      missing,
      manualRequired,
      invalid,
      issues,
      skipped,
      disabled: disabledCount,
      truncated: missing + invalid > issues.length,
      frames: document.querySelectorAll('iframe').length,
    };
  }

  function locate(target) {
    const row = reviewTargets.get(target);
    if (!paused || !current(row)) return fail('字段已改变，请重新检查表单。');
    const el = row.el;
    el.scrollIntoView({ block: 'center', inline: 'nearest', behavior: 'instant' });
    if (!current(row)) return changed();
    // No focus, click, key event or DOM node. The highlight expires by itself.
    try {
      const frame = { outline: '3px solid #2464ee', outlineOffset: '5px' };
      el.animate([frame, frame], { duration: 2600 });
    } catch {}
    return { ok: true };
  }

  function visibleText(probing = false) {
    if (!document.body) return '';
    const limit = probing ? 500000 : 6000;
    const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
    let text = '',
      n,
      left = probing ? 50000 : 8000;
    while (left-- && (n = walker.nextNode()) && text.length < limit) {
      const p = n.parentElement;
      if (!p || p.closest(noText) || !visible(p) || getComputedStyle(p).webkitTextSecurity !== 'none')
        continue;
      const line = clean(n.nodeValue, limit);
      if (probing) text += line + '\n';
      else if (line && !secret.test(line)) text += redactValue(line) + '\n';
    }
    return text.slice(0, limit);
  }
  function probe(args) {
    const filter = clean(args.filter, 100).toLocaleLowerCase();
    const text = args.text || args.goneText ? visibleText(true) : '';
    const checks = {
      filter:
        !filter ||
        Array.from(document.querySelectorAll(fieldSelector)).some((el) =>
          describe(el)?.label.toLocaleLowerCase().includes(filter),
        ),
      text: !args.text || text.includes(args.text),
      goneText: !args.goneText || !text.includes(args.goneText),
    };
    return { ok: true, ...checks, matched: checks.filter && checks.text && checks.goneText };
  }
  function read(args) {
    refs.clear();
    const skip = Number.isSafeInteger(args.offset) && args.offset > 0 ? Math.min(args.offset, 10000) : 0;
    const controls = [];
    const filter = clean(args.filter, 100).toLocaleLowerCase();
    let next = null,
      size = 0,
      skipped = 0;
    for (const el of document.querySelectorAll(fieldSelector)) {
      const info = describe(el);
      if (!info || (filter && !info.label.toLocaleLowerCase().includes(filter))) continue;
      if (skipped < skip) {
        skipped++;
        continue;
      }
      if (controls.length >= 100 || size >= 44000) {
        next = skip + controls.length;
        break;
      }
      const control = { ...info };
      if (!info.sensitive) {
        const ref = uuid();
        refs.set(ref, { el, href: location.href, sig: occurrence(el), info });
        control.ref = ref;
        if (
          args.values === true &&
          (isRich(el) || el.matches('input,textarea,select')) &&
          !blocked(el, info.label) &&
          getComputedStyle(el).webkitTextSecurity === 'none'
        ) {
          const rawValue = isRich(el) ? el.textContent : el.value;
          control.value = redactValue(clean(rawValue, 400));
        }
      }
      size += JSON.stringify(control).length;
      controls.push(control);
    }
    const result = { ok: true, mode, controls, next, skipped, ...undoState() };
    if (args.text === true) result.text = visibleText();
    return result;
  }
  function set(row, value) {
    const { el } = row;
    if (isRich(el)) {
      const init = { bubbles: true, composed: true, inputType: 'insertReplacementText', data: value };
      if (!el.dispatchEvent(new InputEvent('beforeinput', { ...init, cancelable: true })) || !current(row))
        return false;
      el.textContent = value;
      el.dispatchEvent(new InputEvent('input', init));
    } else {
      const select = el.matches('select');
      const proto = select
        ? HTMLSelectElement.prototype
        : el.matches('textarea')
          ? HTMLTextAreaElement.prototype
          : HTMLInputElement.prototype;
      const prop = select ? 'selectedIndex' : 'value';
      Object.getOwnPropertyDescriptor(proto, prop).set.call(el, select ? value[0] : value);
      el.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
    }
    el.dispatchEvent(new Event('change', { bubbles: true }));
    return true;
  }
  function matches(el, value) {
    return JSON.stringify(valueOf(el)) === JSON.stringify(value);
  }
  function fill(args) {
    const changes = args.changes;
    if (!Array.isArray(changes) || !changes.length || changes.length > 30)
      return fail('一次可填 1 到 30 项。');
    if (args.replace === true && mode !== 'interact') return fail('智能填表模式会保留已有内容。');
    const batch = [],
      seen = new Set();
    for (const change of changes) {
      const item = refs.get(change?.ref);
      if (!current(item)) return changed();
      const { el, info } = item;
      if (!info.writable || seen.has(el)) return fail('包含只读或重复字段，未开始填写。');
      if (!empty(el) && !(mode === 'interact' && args.replace === true))
        return fail('已有内容，保留原值。整批未开始填写。');
      seen.add(el);
      let after = change.value;
      if (
        typeof after !== 'string' ||
        after.length > 8192 ||
        (el.maxLength >= 0 && after.length > el.maxLength)
      )
        return fail('字段长度不符合限制。');
      if (el.matches('select')) {
        const options = Array.from(el.options).filter(
          (o) => !o.matches(':disabled') && clean(o.label) === after,
        );
        if (options.length !== 1) return fail('选项不存在或同名，请核对页面。');
        after = [options[0].index, options[0].value];
      } else if (!isRich(el)) {
        const copy = el.cloneNode(false);
        copy.value = after;
        if (copy.value !== after || !copy.validity.valid) return fail('内容不符合字段格式，整批未开始填写。');
      }
      batch.push({ ...item, before: valueOf(el), after });
    }
    const labels = batch.map((x) => x.info.label || x.info.type);
    if (args.preview === true)
      return {
        ok: true,
        preview: true,
        fields: labels,
        planned: batch.map((x) => ({
          label: x.info.label || x.info.type,
          type: x.info.type,
          willReplace: !empty(x.el),
          valuePreview: clean(Array.isArray(x.after) ? x.el.options[x.after[0]]?.label : x.after, 120),
        })),
      };
    refs.clear();
    const applied = [];
    for (const row of batch) {
      if (paused || !current(row)) break;
      if (!set(row, row.after)) break;
      moveCursor(row.el, '填写 ' + (row.info.label || row.info.type));
      applied.push({ ...row, sig: occurrence(row.el) });
      if (!matches(row.el, row.after)) break;
    }
    if (applied.length) {
      // Keep old values only in this document and cap both depth and size.
      undoStack.push(applied);
      while (
        undoStack.length > 5 ||
        undoStack.reduce(
          (n, b) => n + b.reduce((m, x) => m + String(x.before).length + String(x.after).length, 0),
          0,
        ) > 524288
      )
        undoStack.shift();
    }
    const fields = labels.slice(0, applied.length);
    if (applied.length !== batch.length || applied.some((i) => !current(i) || !matches(i.el, i.after))) {
      return fail('页面在填写时发生变化，已停止。请检查原页，勿自动重试。', {
        attempted: fields,
        ...undoState(),
      });
    }
    return { ok: true, fields, ...undoState() };
  }
  function restore() {
    const undo = undoStack.at(-1);
    if (!undo || !undo.every((i) => current(i) && matches(i.el, i.after))) {
      undoStack.length = 0;
      return fail('记录已失效或内容有变化，保留现状。', { ...undoState() });
    }
    refs.clear();
    const batch = undoStack.pop();
    const fields = [];
    for (const row of batch.slice().reverse()) {
      if (!current(row)) break;
      if (!set(row, row.before)) break;
      fields.push(row.info.label || row.info.type);
    }
    if (fields.length !== batch.length || batch.some((i) => !matches(i.el, i.before))) {
      undoStack.length = 0;
      return fail('页面在撤回时变化，请检查原页。', { attempted: fields, ...undoState() });
    }
    return { ok: true, fields, ...undoState() };
  }
  function isSafeFillWidget(el) {
    const control = el.closest('button,input') || el.closest('label')?.control;
    if (
      !el.matches(widgets) ||
      el.closest('a[href],area[href]') ||
      ['submit', 'reset', 'image', 'file', 'password'].includes(control?.type)
    )
      return false;
    return !destructive.test(
      [
        label(el),
        humanText(el),
        humanText(control?.labels?.[0]),
        el.title,
        control?.getAttribute('aria-label'),
      ].join(' '),
    );
  }
  function outside(target) {
    const effective = target ?? document.querySelector('base[target]')?.getAttribute('target') ?? '';
    return !['', '_self', '_top', '_parent'].includes(effective.toLowerCase());
  }
  function clickTarget(el) {
    if (mode === 'fill' && !isSafeFillWidget(el)) return null;
    const control = el.closest('button,input') || el.closest('label')?.control;
    if (
      control &&
      (control.matches('input[type=file],input[type=password],[formtarget]') ||
        blocked(control, label(control)) ||
        disabled(control))
    )
      return null;
    if (control?.form && ['submit', 'image'].includes(control.type)) {
      const url = control.hasAttribute('formaction') ? control.formAction : control.form.action;
      if (!/^https?:/i.test(url) || outside(control.form.getAttribute('target'))) return null;
    }
    const link = el.closest('a[href],area[href]');
    if (link) {
      if (link.hasAttribute('download') || !/^https?:$/.test(link.protocol) || link.username || link.password)
        return null;
      if (outside(link.getAttribute('target'))) {
        if (
          mode !== 'interact' ||
          link.protocol !== location.protocol ||
          !(
            link.origin === location.origin ||
            (site && (link.hostname === site || link.hostname.endsWith('.' + site)))
          )
        )
          return null;
        return link.href;
      }
    }
    return true;
  }
  function click(args) {
    const item = refs.get(args.ref);
    if (!current(item) || disabled(item.el)) return changed();
    const target = clickTarget(item.el);
    if (!target) return fail('当前模式或目标不允许此点击，未点击。请交给用户处理。');
    refs.clear();
    const result = { ok: true, clicked: item.info.label, ...undoState() };
    moveCursor(item.el, '点击 ' + item.info.label);
    if (typeof target === 'string') return { ...result, openInBackground: target };
    for (const type of ['pointerdown', 'mousedown', 'pointerup', 'mouseup']) {
      const down = type.endsWith('down');
      const EventType = type.startsWith('pointer') ? PointerEvent : MouseEvent;
      const init = {
        bubbles: true,
        cancelable: true,
        composed: true,
        button: 0,
        buttons: down ? 1 : 0,
        pointerType: 'mouse',
        isPrimary: true,
      };
      item.el.dispatchEvent(new EventType(type, init));
      if (!item.el.isConnected || disabled(item.el) || clickTarget(item.el) !== true) return changed();
    }
    item.el.click();
    return result;
  }
  function press(args) {
    if (
      ![
        'Enter',
        'Tab',
        'Escape',
        'ArrowUp',
        'ArrowDown',
        'ArrowLeft',
        'ArrowRight',
        'Space',
        'Backspace',
      ].includes(args.key) ||
      (mode !== 'interact' && ['Enter', 'Backspace'].includes(args.key))
    )
      return fail('当前模式不允许此按键。');
    const item = refs.get(args.ref);
    if (
      args.ref !== undefined &&
      (!current(item) ||
        disabled(item.el) ||
        (mode === 'fill' &&
          args.key === 'Space' &&
          (destructive.test(label(item.el)) ||
            (item.el.closest('a[href],button,input[type=submit],input[type=reset],input[type=image]') &&
              !isSafeFillWidget(item.el)))))
    )
      return changed();
    const el = item?.el || document.body;
    if (!el) return changed();
    if (item) moveCursor(el, '按键 ' + args.key);
    const init = {
      key: args.key === 'Space' ? ' ' : args.key,
      code: args.key,
      bubbles: true,
      cancelable: true,
      composed: true,
    };
    el.dispatchEvent(new KeyboardEvent('keydown', init));
    if (['Enter', 'Space'].includes(args.key)) el.dispatchEvent(new KeyboardEvent('keypress', init));
    el.dispatchEvent(new KeyboardEvent('keyup', init));
    return { ok: true, key: args.key, dispatched: true };
  }
  function dispatch(msg) {
    if (!msg || msg.origin !== location.origin || !msg.session) return changed();
    if (msg.op === 'start') {
      if (session === msg.session && msg.epoch < leaseEpoch) return changed();
      if (session !== msg.session) stop();
      reviewTargets.clear();
      refs.clear();
      session = msg.session;
      leaseEpoch = msg.epoch || 0;
      site = msg.args?.site;
      paused = false;
      mode = msg.mode;
      renderHud();
      return { ok: true, ...undoState() };
    }
    if (msg.session !== session) return changed();
    if (msg.op === 'stop') {
      stop();
      return { ok: true };
    }
    if (msg.op === 'pause') {
      if (msg.epoch < leaseEpoch) return changed();
      leaseEpoch = msg.epoch || 0;
      paused = true;
      mode = msg.mode;
      refs.clear();
      renderHud();
      return { ok: true };
    }
    if (msg.epoch && msg.epoch !== leaseEpoch) return changed();
    if (msg.op === 'localUndo' && paused) return restore();
    if (msg.op === 'localReview') return review(true);
    if (msg.op === 'localLocate') return locate(msg.args?.target);
    if (paused || msg.mode !== mode) return fail('用户正在接手。');
    const args = msg.args || {};
    if (msg.op === 'cursor' && isTop) {
      displayCursor(args);
      return { ok: true };
    }
    if (msg.op === 'chrome_read') return read(args);
    if (msg.op === 'chrome_review') return review();
    if (msg.op === 'chrome_wait_probe') return probe(args);
    if (mode === 'view') return fail('只读模式仅允许查看和检查。');
    if (msg.op === 'chrome_fill') return fill(args);
    if (msg.op === 'chrome_undo') return restore();
    if (msg.op === 'chrome_scroll' && Number.isInteger(args.dy) && Math.abs(args.dy) <= 3000) {
      if (args.ref !== undefined && !current(refs.get(args.ref))) return changed();
      refs.clear();
      window.scrollBy({ top: args.dy, behavior: 'instant' });
      return { ok: true };
    }
    if (msg.op === 'chrome_click') return click(args);
    if (msg.op === 'chrome_press') return press(args);
    return fail('该模式不允许此操作。');
  }
  chrome.runtime.onMessage.addListener((msg, sender, reply) => {
    if (sender.id !== chrome.runtime.id) return;
    try {
      cursorUpdate = null;
      const result = dispatch(msg);
      if (cursorUpdate) result.cursor = cursorUpdate;
      reply(result);
    } catch {
      reply(fail('网页控件不兼容，请检查原页。'));
    }
  });
  return location.origin;
})();
