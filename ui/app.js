// Depot operator console — vanilla ES module.
//
// Safe DOM only: every node is built with createElement + textContent, never
// innerHTML, so a bucket name or object key carrying `<script>` renders as
// text. Zero inline event handlers — every listener is bound here, so the page
// loads under a strict `script-src 'self'` CSP with no 'unsafe-inline'.
//
// Admin-plane auth: the gateway's edge `http::Rest` names `OperatorBearer` as
// its `principals` and `AdminRoles` as its `roles` source, and the three
// `/admin/v1/{status,nodes,activity}` rows are declarative `DepotApi` rows
// carrying `requires: [admin]` — the same role gate the mounted `ws::Hub` at
// `/admin/v1/ws` names on its `AdminActivity` binding. The refusal policy is
// the compiler's, not this file's: a caller with no bearer is refused `403`
// (the anonymous `public` principal does not hold `admin`) and a wrong or
// stale bearer is refused `401` (`OperatorBearer` rejects it); either one
// clears the stored token and re-opens the operator bearer prompt.
//
// The token is held in sessionStorage and attached only on `/admin/v1/*` paths
// and on the ws URL. The `/api/*` rows declare no `requires:` and are reached
// under `anonymous: "public"`, so the console sends the bearer only where the
// admin plane asks for it.

// ── Constants ───────────────────────────────────────────────────────────────

// The mounted hub's declared topic name (`hale 0.52.0`+ exposes imported
// Layer-0 topics cleanly as `AdminActivity` on the wire and in `/.description`).
const SUBSCRIBE_TOPIC = 'AdminActivity';

const TOKEN_KEY = 'depot.ui.token';
const THEME_KEY = 'depot.ui.theme';
const THEMES = ['carbon', 'paper', 'contrast', 'contrast-light', 'blueprint', 'vfd', 'ledger'];

// ── Small DOM helpers (no innerHTML anywhere) ───────────────────────────────

function el(tag, cls, text) {
  const n = document.createElement(tag);
  if (cls) n.className = cls;
  if (text !== undefined && text !== null) n.textContent = String(text);
  return n;
}

function clear(node) {
  while (node.firstChild) node.removeChild(node.firstChild);
}

function mount(node, ...kids) {
  clear(node);
  for (const k of kids) if (k) node.appendChild(k);
}

function bytes(n) {
  const v = Number(n) || 0;
  if (v < 1024) return `${v} B`;
  if (v < 1024 * 1024) return `${(v / 1024).toFixed(1)} KiB`;
  if (v < 1024 * 1024 * 1024) return `${(v / 1048576).toFixed(1)} MiB`;
  return `${(v / 1073741824).toFixed(2)} GiB`;
}

function toast(msg, kind) {
  const t = document.getElementById('toast');
  if (!t) return;
  t.textContent = msg;
  t.className = 'toast' + (kind ? ' ' + kind : '');
  t.hidden = false;
  clearTimeout(toast._timer);
  toast._timer = setTimeout(() => { t.hidden = true; }, 4000);
}

// ── Auth state ──────────────────────────────────────────────────────────────

const auth = {
  token: sessionStorage.getItem(TOKEN_KEY) || '',
  required: true,

  get() { return this.token; },

  set(tok) {
    this.token = tok || '';
    if (this.token) sessionStorage.setItem(TOKEN_KEY, this.token);
    else sessionStorage.removeItem(TOKEN_KEY);
  },

  // The header the admin plane wants: `OperatorBearer` reads the token from
  // `Authorization: Bearer …`, and `AdminRoles` checks it holds `admin`.
  adminHeaders(extra) {
    const h = Object.assign({}, extra || {});
    if (this.token) h['Authorization'] = 'Bearer ' + this.token;
    return h;
  },

  showPrompt() {
    const scrim = document.getElementById('auth-scrim');
    const input = document.getElementById('auth-token-input');
    if (!scrim) return;
    scrim.hidden = false;
    if (input) { input.value = ''; input.focus(); }
  },

  hidePrompt() {
    const scrim = document.getElementById('auth-scrim');
    if (scrim) scrim.hidden = true;
  },

  render() {
    const box = document.getElementById('auth-status');
    const txt = document.getElementById('auth-status-text');
    if (!box || !txt) return;
    if (!this.required) {
      box.dataset.state = 'dev';
      txt.textContent = 'dev mode (open)';
    } else if (this.token) {
      box.dataset.state = 'ok';
      txt.textContent = 'token set';
    } else {
      box.dataset.state = 'bad';
      txt.textContent = 'token required';
    }
  },
};

// ── HTTP: one place that knows which paths carry a bearer ───────────────────

// A refused admin-plane call. The declarative `requires: [admin]` gate refuses
// anonymously with `403` (the `public` principal holds no `admin` role) and
// refuses a bad or stale bearer with `401` (`OperatorBearer` rejects it), so
// BOTH statuses mean the same thing to the console: the stored token is not
// good enough — clear it and re-open the operator bearer prompt.
const AUTH_REFUSAL_STATUSES = [401, 403];

function isAuthRefusal(status) {
  return AUTH_REFUSAL_STATUSES.includes(status);
}

async function api(path, opts) {
  const options = Object.assign({ method: 'GET' }, opts || {});
  const isAdmin = path.startsWith('/admin/v1/');
  const headers = Object.assign({}, options.headers || {});
  if (isAdmin) Object.assign(headers, auth.adminHeaders());
  if (options.body && typeof options.body === 'string') {
    headers['Content-Type'] = headers['Content-Type'] || 'application/json';
  }
  options.headers = headers;
  const resp = await fetch(path, options);
  if (isAdmin && isAuthRefusal(resp.status)) {
    auth.set('');
    auth.render();
    auth.showPrompt();
    throw new Error(resp.status === 403 ? 'forbidden (admin role required)' : 'unauthorized');
  }
  return resp;
}

async function apiJson(path, opts) {
  const r = await api(path, opts);
  if (!r.ok) {
    let detail = '';
    try {
      const j = await r.json();
      detail = j.refusal ? j.refusal.reason
        : (j.NotFound || j.Conflict || j.Invalid || j.QuotaExceeded || j.BackendDown || j.Internal || '');
    } catch (_) { detail = ''; }
    throw new Error(`${r.status} ${detail}`.trim());
  }
  if (r.status === 204) return null;
  return r.json();
}

// ── Theme ───────────────────────────────────────────────────────────────────

function applyTheme(choice) {
  const root = document.documentElement;
  let theme = choice;
  if (choice === 'auto') {
    const dark = window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches;
    theme = dark ? 'carbon' : 'paper';
  }
  if (!THEMES.includes(theme)) theme = 'carbon';
  root.setAttribute('data-theme', theme);
  const ev = document.getElementById('ev-theme');
  if (ev) ev.textContent = choice === 'auto' ? `auto (${theme})` : theme;
}

function initTheme() {
  const saved = localStorage.getItem(THEME_KEY) || 'carbon';
  const sel = document.getElementById('theme-select');
  if (sel) {
    sel.value = saved;
    sel.addEventListener('change', () => {
      localStorage.setItem(THEME_KEY, sel.value);
      applyTheme(sel.value);
    });
  }
  applyTheme(saved);
  if (window.matchMedia) {
    const mq = window.matchMedia('(prefers-color-scheme: dark)');
    if (mq.addEventListener) {
      mq.addEventListener('change', () => {
        if ((localStorage.getItem(THEME_KEY) || 'carbon') === 'auto') applyTheme('auto');
      });
    }
  }
}

// ── Live feed: ws::Hub client with reconnect backoff ────────────────────────

const live = {
  ws: null,
  subscribed: false,
  backoff: 1000,
  timer: null,
  handlers: new Set(),
  activityCount: 0,

  onActivity(fn) { this.handlers.add(fn); },
  offActivity(fn) { this.handlers.delete(fn); },

  // Every `.ws-badge` on screen (the evidence bar and the Overview panel's own
  // badge) tracks the one connection: one state, one place to update it.
  state: 'down',
  stateText: 'idle',

  setBadge(state, text) {
    this.state = state;
    this.stateText = text;
    for (const b of document.querySelectorAll('.ws-badge')) {
      b.dataset.state = state;
      const t = b.id === 'ws-badge'
        ? document.getElementById('ws-badge-text')
        : b.lastElementChild;
      if (t) t.textContent = text;
    }
  },

  url() {
    const proto = location.protocol === 'https:' ? 'wss:' : 'ws:';
    // `ws::Hub` has no `anonymous:` option and rejects an absent credential
    // before invoking `OperatorBearer::principal`. When `/admin/v1/status`
    // reported standalone open dev mode (`auth_required: false`), pass a
    // non-empty placeholder so `OperatorBearer` admits the dev console; when
    // auth is enforced, send only the real stored bearer.
    const tok = auth.get() || (!auth.required ? 'dev' : '');
    const q = tok ? '?access_token=' + encodeURIComponent(tok) : '';
    return `${proto}//${location.host}/admin/v1/ws${q}`;
  },

  connect() {
    if (this.ws && (this.ws.readyState === WebSocket.OPEN || this.ws.readyState === WebSocket.CONNECTING)) return;
    if (auth.required && !auth.get()) {
      this.setBadge('down', 'token required');
      return;
    }
    this.setBadge('connecting', 'connecting');
    let ws;
    try { ws = new WebSocket(this.url()); }
    catch (_) { this.schedule(); return; }
    this.ws = ws;

    ws.addEventListener('open', () => {
      // The subscribe frame is the only thing this hub accepts; anything else
      // comes back as {"type":"refusal",...}.
      try {
        ws.send(JSON.stringify({ type: 'subscribe', topic: SUBSCRIBE_TOPIC }));
      } catch (_) { /* falls through to the close path */ }
    });

    ws.addEventListener('message', (ev) => {
      let msg = null;
      try { msg = JSON.parse(ev.data); } catch (_) { return; }
      if (!msg || typeof msg !== 'object') return;
      if (msg.type === 'subscribed') {
        this.subscribed = true;
        this.backoff = 1000;
        this.setBadge('live', 'live');
        return;
      }
      if (msg.type === 'refusal') {
        // The hub's `AdminActivity` binding carries `requires: [admin]`, so a
        // refusal is either an unauthenticated bearer (`unauthenticated`) or a
        // principal that does not hold `admin` (`forbidden`): both clear the
        // stored token and re-open the operator bearer prompt.
        const kind = msg.refusal && msg.refusal.kind;
        if ((kind === 'unauthenticated' || kind === 'forbidden') && auth.required) {
          auth.set('');
          auth.render();
          auth.showPrompt();
        }
        this.setBadge('down', kind || 'refused');
        return;
      }
      if (msg.type === 'event' && msg.payload) {
        this.activityCount += 1;
        const evCount = document.getElementById('ev-activity');
        if (evCount) evCount.textContent = String(this.activityCount);
        for (const fn of this.handlers) {
          try { fn(msg.payload); } catch (_) { /* one bad view must not kill the feed */ }
        }
      }
    });

    ws.addEventListener('close', () => {
      this.subscribed = false;
      this.setBadge('down', 'reconnecting');
      this.schedule();
    });

    ws.addEventListener('error', () => {
      this.setBadge('down', 'error');
    });
  },

  schedule() {
    clearTimeout(this.timer);
    const delay = Math.min(this.backoff, 30000);
    this.backoff = Math.min(this.backoff * 2, 30000);
    this.timer = setTimeout(() => this.connect(), delay);
  },

  close() {
    clearTimeout(this.timer);
    if (this.ws) { try { this.ws.close(); } catch (_) {} }
    this.ws = null;
  },
};

// ── Routing ─────────────────────────────────────────────────────────────────

const ROUTES = ['/', '/buckets', '/nodes', '/activity'];

function currentRoute() {
  const p = location.pathname.replace(/\/+$/, '') || '/';
  return ROUTES.includes(p) ? p : '/';
}

function setNote(text) {
  const n = document.getElementById('view-note');
  if (n) n.textContent = text;
}

function setTitle(text) {
  const t = document.getElementById('view-title');
  if (t) t.textContent = text;
  document.title = `Depot — ${text}`;
}

function markNav(route) {
  for (const a of document.querySelectorAll('[data-route]')) {
    if (a.getAttribute('data-route') === route) a.setAttribute('aria-current', 'page');
    else a.removeAttribute('aria-current');
  }
}

// ── View: overview ──────────────────────────────────────────────────────────

async function renderOverview(canvas) {
  setTitle('overview');
  const kpiGrid = el('div', 'kpi-grid');
  const livePanel = el('section', 'panel');
  const head = el('div', 'panel-head');
  head.appendChild(el('div', 'panel-title', 'live activity'));
  const ws = el('span', 'ws-badge');
  ws.dataset.state = live.state;
  ws.appendChild(el('span', 'pip'));
  ws.appendChild(el('span', null, live.stateText));
  head.appendChild(ws);
  const table = el('table', 'data');
  const tbody = el('tbody');
  table.appendChild(tbody);
  livePanel.appendChild(head);
  livePanel.appendChild(document.createElement('hr')).className = 'panel-rule';
  livePanel.appendChild(table);
  mount(canvas, kpiGrid, livePanel);

  const cards = [
    ['buckets', '—'], ['objects', '—'], ['stored', '—'],
    ['tickets', '—'], ['commits', '—'], ['nodes', '—'],
  ];
  const values = {};
  for (const [label, v] of cards) {
    const c = el('div', 'kpi');
    c.appendChild(el('div', 'kpi-label', label));
    const val = el('div', 'kpi-value', v);
    c.appendChild(val);
    kpiGrid.appendChild(c);
    values[label] = val;
  }

  function row(entry) {
    const tr = document.createElement('tr');
    tr.appendChild(el('td', null, entry.seq));
    tr.appendChild(el('td', null, entry.kind));
    tr.appendChild(el('td', null, entry.bucket));
    tr.appendChild(el('td', null, entry.key || '—'));
    tr.appendChild(el('td', null, bytes(entry.size)));
    tr.appendChild(el('td', null, entry.node_id));
    return tr;
  }

  try {
    const s = await apiJson('/admin/v1/status');
    values.buckets.textContent = s.buckets;
    values.objects.textContent = s.objects;
    values.stored.textContent = bytes(s.total_bytes);
    values.tickets.textContent = s.tickets_minted;
    values.commits.textContent = s.commits_recorded;
    values.nodes.textContent = s.known_nodes;
    const gw = document.getElementById('ev-gateway');
    if (gw) gw.textContent = `${s.service} ${s.version}`;
    auth.required = !!s.auth_required;
    auth.render();
    setNote(`auth_required=${s.auth_required} ui_enabled=${s.ui_enabled}`);
  } catch (e) {
    setNote(String(e.message || e));
  }

  try {
    const a = await apiJson('/admin/v1/activity');
    for (const entry of a.entries || []) tbody.appendChild(row(entry));
    const evCount = document.getElementById('ev-activity');
    if (evCount) evCount.textContent = String(a.total);
    live.activityCount = Number(a.total) || 0;
  } catch (e) {
    const tr = document.createElement('tr');
    const td = el('td', 'table-empty', 'activity unavailable: ' + (e.message || e));
    td.colSpan = 6;
    tr.appendChild(td);
    tbody.appendChild(tr);
  }

  const onLive = (entry) => {
    tbody.insertBefore(row(entry), tbody.firstChild);
    while (tbody.children.length > 50) tbody.removeChild(tbody.lastChild);
  };
  live.onActivity(onLive);
  viewCleanup = () => live.offActivity(onLive);
}

// ── View: buckets & objects ─────────────────────────────────────────────────

async function renderBuckets(canvas) {
  setTitle('buckets & objects');
  const listPanel = el('section', 'panel');
  const listHead = el('div', 'panel-head');
  listHead.appendChild(el('div', 'panel-title', 'buckets'));
  const refreshBtn = el('button', 'ghost tiny', 'refresh');
  refreshBtn.type = 'button';
  listHead.appendChild(refreshBtn);
  const listTable = el('table', 'data');
  const listBody = el('tbody');
  listTable.appendChild(listBody);
  listPanel.appendChild(listHead);
  listPanel.appendChild(document.createElement('hr')).className = 'panel-rule';
  listPanel.appendChild(listTable);

  const createPanel = el('section', 'panel');
  createPanel.appendChild(el('div', 'panel-title', 'new bucket'));
  const form = el('div', 'form-row');
  const nameField = el('div', 'field');
  nameField.appendChild(el('label', null, 'bucket name'));
  const nameInput = el('input');
  nameInput.type = 'text';
  nameInput.placeholder = 'media';
  nameField.appendChild(nameInput);
  const quotaField = el('div', 'field');
  quotaField.appendChild(el('label', null, 'quota bytes'));
  const quotaInput = el('input');
  quotaInput.type = 'number';
  quotaInput.value = '1048576';
  quotaField.appendChild(quotaInput);
  const createBtn = el('button', null, 'create');
  createBtn.type = 'button';
  form.appendChild(nameField);
  form.appendChild(quotaField);
  form.appendChild(createBtn);
  createPanel.appendChild(form);

  const objPanel = el('section', 'panel');
  const objHead = el('div', 'panel-head');
  objHead.appendChild(el('div', 'panel-title', 'objects'));
  const objLabel = el('span', 'view-note', 'select a bucket');
  objHead.appendChild(objLabel);
  const objTable = el('table', 'data');
  const objBody = el('tbody');
  objTable.appendChild(objBody);
  objPanel.appendChild(objHead);
  objPanel.appendChild(document.createElement('hr')).className = 'panel-rule';
  objPanel.appendChild(objTable);

  const uploadRow = el('div', 'form-row');
  const fileField = el('div', 'field');
  fileField.appendChild(el('label', null, 'object key'));
  const keyInput = el('input');
  keyInput.type = 'text';
  keyInput.placeholder = 'docs/report.txt';
  fileField.appendChild(keyInput);
  const pickField = el('div', 'field');
  pickField.appendChild(el('label', null, 'file'));
  const fileInput = document.createElement('input');
  fileInput.type = 'file';
  pickField.appendChild(fileInput);
  const upBtn = el('button', null, 'upload');
  upBtn.type = 'button';
  uploadRow.appendChild(fileField);
  uploadRow.appendChild(pickField);
  uploadRow.appendChild(upBtn);
  objPanel.appendChild(uploadRow);

  mount(canvas, listPanel, createPanel, objPanel);

  let selected = '';

  function gauge(used, max) {
    const g = el('div', 'gauge');
    const track = el('div', 'gauge-track');
    const fill = el('div', 'gauge-fill');
    const pct = max > 0 ? Math.min(100, (used / max) * 100) : 0;
    fill.style.width = pct.toFixed(1) + '%';
    fill.className = 'gauge-fill' + (pct >= 90 ? ' bad' : pct >= 70 ? ' warn' : ' ok');
    track.appendChild(fill);
    const meta = el('div', 'gauge-meta');
    meta.appendChild(el('span', null, `${bytes(used)} / ${bytes(max)}`));
    meta.appendChild(el('span', null, pct.toFixed(1) + '%'));
    g.appendChild(track);
    g.appendChild(meta);
    return g;
  }

  // Inline PATCH row for one bucket: `PATCH /api/buckets/{name}` carries only
  // the fields the operator changed (`x?: T` optional PATCH fields on the
  // gateway's `PatchBucket`), so untouched fields stay as the catalog holds
  // them and the server's `has_*` flags decide what actually moves.
  function togglePatch(bucketRow, b) {
    const next = bucketRow.nextElementSibling;
    if (next && next.dataset && next.dataset.patchRow === b.name) {
      next.remove();
      return;
    }
    const tr = document.createElement('tr');
    tr.dataset.patchRow = b.name;
    const td = el('td');
    td.colSpan = 4;
    const form = el('div', 'form-row');

    const clsField = el('div', 'field');
    clsField.appendChild(el('label', null, 'storage class'));
    const clsSel = el('select');
    for (const c of ['', 'hot', 'warm', 'cold']) {
      const o = document.createElement('option');
      o.value = c;
      o.textContent = c || 'unchanged';
      clsSel.appendChild(o);
    }
    clsSel.value = '';
    clsField.appendChild(clsSel);

    const beField = el('div', 'field');
    beField.appendChild(el('label', null, 'backend'));
    const beSel = el('select');
    for (const k of ['', 'local', 'mount', 'object']) {
      const o = document.createElement('option');
      o.value = k;
      o.textContent = k || 'unchanged';
      beSel.appendChild(o);
    }
    beSel.value = '';
    beField.appendChild(beSel);

    const maxField = el('div', 'field');
    maxField.appendChild(el('label', null, 'quota bytes'));
    const maxInput = el('input');
    maxInput.type = 'number';
    maxInput.placeholder = String(Number(b.max_bytes) || 0);
    maxField.appendChild(maxInput);

    const apply = el('button', null, 'apply patch');
    apply.type = 'button';
    apply.addEventListener('click', async () => {
      const body = { name: b.name };
      if (clsSel.value) body.storage_class = clsSel.value;
      if (beSel.value) body.backend = beSel.value;
      if (maxInput.value.trim() !== '') body.max_bytes = Number(maxInput.value);
      if (Object.keys(body).length === 1) { toast('nothing to patch', 'bad'); return; }
      try {
        await apiJson('/api/buckets/' + encodeURIComponent(b.name), {
          method: 'PATCH',
          body: JSON.stringify(body),
        });
        toast(`patched ${b.name}`, 'ok');
        await loadBuckets();
      } catch (e) { toast('patch bucket failed: ' + e.message, 'bad'); }
    });

    form.appendChild(clsField);
    form.appendChild(beField);
    form.appendChild(maxField);
    form.appendChild(apply);
    td.appendChild(form);
    tr.appendChild(td);
    bucketRow.parentNode.insertBefore(tr, bucketRow.nextSibling);
  }

  async function loadBuckets() {
    try {
      const data = await apiJson('/api/buckets');
      clear(listBody);
      if (!data.buckets || data.buckets.length === 0) {
        const tr = document.createElement('tr');
        const td = el('td', 'table-empty', 'no buckets yet');
        td.colSpan = 4;
        tr.appendChild(td);
        listBody.appendChild(tr);
        return;
      }
      for (const b of data.buckets) {
        const tr = document.createElement('tr');
        const nameTd = el('td', null, b.name);
        tr.appendChild(nameTd);
        const quotaTd = document.createElement('td');
        quotaTd.appendChild(gauge(Number(b.used_bytes) || 0, Number(b.max_bytes) || 0));
        tr.appendChild(quotaTd);
        const clsTd = el('td', null, b.storage_class + ' / ' + b.backend);
        tr.appendChild(clsTd);
        const actTd = el('td');
        const openBtn = el('button', 'ghost tiny', 'objects');
        openBtn.type = 'button';
        openBtn.addEventListener('click', () => { selected = b.name; objLabel.textContent = selected; loadObjects(); });
        const patchBtn = el('button', 'ghost tiny', 'patch');
        patchBtn.type = 'button';
        patchBtn.addEventListener('click', () => togglePatch(tr, b));
        const delBtn = el('button', 'danger tiny', 'delete');
        delBtn.type = 'button';
        delBtn.addEventListener('click', async () => {
          try {
            await apiJson('/api/buckets/' + encodeURIComponent(b.name), { method: 'DELETE' });
            if (selected === b.name) { selected = ''; objLabel.textContent = 'select a bucket'; clear(objBody); }
            await loadBuckets();
          } catch (e) { toast('delete bucket failed: ' + e.message, 'bad'); }
        });
        actTd.appendChild(openBtn);
        actTd.appendChild(document.createTextNode(' '));
        actTd.appendChild(patchBtn);
        actTd.appendChild(document.createTextNode(' '));
        actTd.appendChild(delBtn);
        tr.appendChild(actTd);
        listBody.appendChild(tr);
      }
    } catch (e) {
      toast('bucket list failed: ' + e.message, 'bad');
    }
  }

  async function loadObjects() {
    if (!selected) return;
    try {
      const data = await apiJson('/api/buckets/' + encodeURIComponent(selected) + '/objects');
      clear(objBody);
      if (!data.objects || data.objects.length === 0) {
        const tr = document.createElement('tr');
        const td = el('td', 'table-empty', 'bucket is empty');
        td.colSpan = 5;
        tr.appendChild(td);
        objBody.appendChild(tr);
        return;
      }
      for (const o of data.objects) {
        const tr = document.createElement('tr');
        tr.appendChild(el('td', null, o.key));
        tr.appendChild(el('td', null, bytes(o.size)));
        tr.appendChild(el('td', null, o.node_id));
        tr.appendChild(el('td', null, o.sha256.slice(0, 16) + '…'));
        const actTd = el('td');
        const dlBtn = el('button', 'ghost tiny', 'download');
        dlBtn.type = 'button';
        dlBtn.addEventListener('click', () => downloadObject(o.bucket, o.key));
        const delBtn = el('button', 'danger tiny', 'delete');
        delBtn.type = 'button';
        delBtn.addEventListener('click', async () => {
          try {
            await apiJson('/api/objects/' + encodeURIComponent(o.bucket) + '/' + encodeURIComponent(o.key),
              { method: 'DELETE' });
            await loadObjects();
            await loadBuckets();
          } catch (e) { toast('delete object failed: ' + e.message, 'bad'); }
        });
        actTd.appendChild(dlBtn);
        actTd.appendChild(document.createTextNode(' '));
        actTd.appendChild(delBtn);
        tr.appendChild(actTd);
        objBody.appendChild(tr);
      }
    } catch (e) {
      toast('object list failed: ' + e.message, 'bad');
    }
  }

  // Download: mint a one-time presigned GET on the gateway, then fetch it
  // directly from the storage node (the node carries CORS allow headers).
  async function downloadObject(bucket, key) {
    try {
      const t = await apiJson('/api/objects/' + encodeURIComponent(bucket) + '/' + encodeURIComponent(key));
      const resp = await fetch(t.download_url);
      if (!resp.ok) throw new Error('node answered ' + resp.status);
      const blob = await resp.blob();
      const url = URL.createObjectURL(blob);
      const a = document.createElement('a');
      a.href = url;
      a.download = key.split('/').pop() || 'object';
      document.body.appendChild(a);
      a.click();
      document.body.removeChild(a);
      setTimeout(() => URL.revokeObjectURL(url), 1000);
    } catch (e) {
      toast('download failed: ' + e.message, 'bad');
    }
  }

  // Upload: hash the bytes in the browser (crypto.subtle SHA-256), mint the
  // upload ticket, then PUT the blob straight at the storage node's presigned
  // URL — the gateway never carries the bytes.
  async function uploadObject() {
    if (!selected) { toast('select a bucket first', 'bad'); return; }
    const file = fileInput.files && fileInput.files[0];
    if (!file) { toast('choose a file first', 'bad'); return; }
    const key = keyInput.value.trim() || file.name;
    try {
      const buf = await file.arrayBuffer();
      const digest = await crypto.subtle.digest('SHA-256', buf);
      const hex = Array.from(new Uint8Array(digest))
        .map((b) => b.toString(16).padStart(2, '0')).join('');
      const ticket = await apiJson('/api/uploads', {
        method: 'POST',
        body: JSON.stringify({
          bucket: selected,
          key,
          size: buf.byteLength,
          sha256: hex,
          content_type: file.type || 'application/octet-stream',
        }),
      });
      const put = await fetch(ticket.upload_url, {
        method: ticket.method || 'PUT',
        body: buf,
        headers: { 'Content-Type': file.type || 'application/octet-stream' },
      });
      if (!put.ok) throw new Error('node answered ' + put.status);
      toast(`uploaded ${key} (${bytes(buf.byteLength)})`, 'ok');
      await loadObjects();
      await loadBuckets();
    } catch (e) {
      toast('upload failed: ' + e.message, 'bad');
    }
  }

  refreshBtn.addEventListener('click', loadBuckets);
  createBtn.addEventListener('click', async () => {
    const name = nameInput.value.trim();
    if (!name) { toast('bucket name required', 'bad'); return; }
    const max = Number(quotaInput.value) || 1048576;
    try {
      await apiJson('/api/buckets', {
        method: 'POST',
        body: JSON.stringify({ name, max_bytes: max }),
      });
      nameInput.value = '';
      await loadBuckets();
    } catch (e) { toast('create bucket failed: ' + e.message, 'bad'); }
  });
  upBtn.addEventListener('click', uploadObject);

  await loadBuckets();
  viewCleanup = () => {};
}

// ── View: nodes ─────────────────────────────────────────────────────────────

async function renderNodes(canvas) {
  setTitle('nodes');
  const panel = el('section', 'panel');
  const head = el('div', 'panel-head');
  head.appendChild(el('div', 'panel-title', 'registered nodes'));
  const probeBtn = el('button', 'ghost tiny', 'probe stats');
  probeBtn.type = 'button';
  head.appendChild(probeBtn);
  const table = el('table', 'data');
  const thead = document.createElement('thead');
  const htr = document.createElement('tr');
  for (const h of ['node', 'transfer url', 'last seen', 'stats']) {
    htr.appendChild(el('th', null, h));
  }
  thead.appendChild(htr);
  const tbody = document.createElement('tbody');
  table.appendChild(thead);
  table.appendChild(tbody);
  panel.appendChild(head);
  panel.appendChild(document.createElement('hr')).className = 'panel-rule';
  panel.appendChild(table);
  mount(canvas, panel);

  let rows = [];

  async function probeAll() {
    for (const r of rows) {
      const cell = r.statsCell;
      clear(cell);
      cell.appendChild(el('span', 'badge quiet', 'probing…'));
      try {
        const resp = await fetch(r.url + '/node/stats');
        if (!resp.ok) throw new Error('status ' + resp.status);
        const s = await resp.json();
        clear(cell);
        cell.appendChild(el('span', 'badge ok', 'reachable'));
        if (s.local_ok === false) cell.appendChild(el('span', 'badge warn', 'local down'));
        if (s.mount_ok === false) cell.appendChild(el('span', 'badge warn', 'mount unmounted'));
        const cap = Number(s.capacity_bytes) || 0;
        const used = Number(s.used_bytes) || 0;
        const headroom = Math.max(0, cap - used);
        cell.appendChild(document.createTextNode(
          ` used ${bytes(used)} / ${bytes(cap)} · headroom ${bytes(headroom)}`));
      } catch (e) {
        clear(cell);
        cell.appendChild(el('span', 'badge bad', 'unreachable'));
      }
    }
  }

  async function loadNodes() {
    try {
      const data = await apiJson('/admin/v1/nodes');
      clear(tbody);
      rows = [];
      if (!data.nodes || data.nodes.length === 0) {
        const tr = document.createElement('tr');
        const td = el('td', 'table-empty', 'no nodes have checked in');
        td.colSpan = 4;
        tr.appendChild(td);
        tbody.appendChild(tr);
        return;
      }
      for (const n of data.nodes) {
        const tr = document.createElement('tr');
        tr.appendChild(el('td', null, n.node_id));
        tr.appendChild(el('td', null, n.transfer_url));
        tr.appendChild(el('td', null, n.last_seen));
        const statsCell = el('td');
        statsCell.appendChild(el('span', 'badge quiet', '—'));
        tr.appendChild(statsCell);
        tbody.appendChild(tr);
        rows.push({ url: n.transfer_url, statsCell });
      }
    } catch (e) {
      toast('node list failed: ' + e.message, 'bad');
    }
  }

  probeBtn.addEventListener('click', probeAll);
  await loadNodes();
  viewCleanup = () => {};
}

// ── View: activity ──────────────────────────────────────────────────────────

async function renderActivity(canvas) {
  setTitle('activity');
  const panel = el('section', 'panel');
  const head = el('div', 'panel-head');
  head.appendChild(el('div', 'panel-title', 'control-plane activity'));
  const filterField = el('div', null);
  const filter = el('select');
  filter.id = 'activity-filter';
  for (const k of ['', 'put', 'deleted', 'bucket_created', 'bucket_patched', 'bucket_deleted',
                   'multipart_created', 'multipart_aborted']) {
    const opt = document.createElement('option');
    opt.value = k;
    opt.textContent = k || 'all kinds';
    filter.appendChild(opt);
  }
  filterField.appendChild(filter);
  head.appendChild(filterField);
  const table = el('table', 'data');
  const thead = document.createElement('thead');
  const htr = document.createElement('tr');
  for (const h of ['seq', 'kind', 'bucket', 'key', 'size', 'node', 'at']) {
    htr.appendChild(el('th', null, h));
  }
  thead.appendChild(htr);
  const tbody = el('tbody');
  table.appendChild(thead);
  table.appendChild(tbody);
  panel.appendChild(head);
  panel.appendChild(document.createElement('hr')).className = 'panel-rule';
  panel.appendChild(table);
  mount(canvas, panel);

  function matches(entry) {
    return !filter.value || entry.kind === filter.value;
  }

  function row(entry) {
    const tr = document.createElement('tr');
    tr.appendChild(el('td', null, entry.seq));
    const kindTd = document.createElement('td');
    const cls = entry.kind === 'put' ? 'ok'
      : entry.kind === 'deleted' || entry.kind === 'bucket_deleted' ? 'bad'
      : entry.kind.startsWith('multipart') ? 'info' : 'warn';
    kindTd.appendChild(el('span', 'badge ' + cls, entry.kind));
    tr.appendChild(kindTd);
    tr.appendChild(el('td', null, entry.bucket));
    tr.appendChild(el('td', null, entry.key || '—'));
    tr.appendChild(el('td', null, bytes(entry.size)));
    tr.appendChild(el('td', null, entry.node_id));
    tr.appendChild(el('td', null, entry.at));
    return tr;
  }

  function rebuild() {
    // Re-filter what the table already holds: the live stream appends to a
    // ring, so a filter change must not re-fetch.
    for (const tr of Array.from(tbody.children)) {
      const kindBadge = tr.querySelector ? tr.querySelector('.badge') : null;
      const k = kindBadge ? kindBadge.textContent : '';
      tr.style.display = (!filter.value || k === filter.value) ? '' : 'none';
    }
  }

  filter.addEventListener('change', rebuild);

  try {
    const data = await apiJson('/admin/v1/activity');
    for (const entry of data.entries || []) if (matches(entry)) tbody.appendChild(row(entry));
    const evCount = document.getElementById('ev-activity');
    if (evCount) evCount.textContent = String(data.total);
    live.activityCount = Number(data.total) || 0;
  } catch (e) {
    const tr = document.createElement('tr');
    const td = el('td', 'table-empty', 'activity unavailable: ' + (e.message || e));
    td.colSpan = 7;
    tr.appendChild(td);
    tbody.appendChild(tr);
  }

  const onLive = (entry) => {
    if (matches(entry)) tbody.insertBefore(row(entry), tbody.firstChild);
    while (tbody.children.length > 200) tbody.removeChild(tbody.lastChild);
  };
  live.onActivity(onLive);
  viewCleanup = () => live.offActivity(onLive);
}

// ── Router / boot ───────────────────────────────────────────────────────────

let viewCleanup = () => {};

async function render() {
  const canvas = document.getElementById('canvas');
  if (!canvas) return;
  viewCleanup();
  viewCleanup = () => {};
  const route = currentRoute();
  markNav(route);
  const head = document.querySelector('.view-head');
  // Rebuild the head so the view title and note survive a clear() of the canvas.
  const newHead = el('div', 'view-head');
  const t = el('div', 'view-title', '');
  t.id = 'view-title';
  const n = el('div', 'view-note', '');
  n.id = 'view-note';
  newHead.appendChild(t);
  newHead.appendChild(n);
  clear(canvas);
  canvas.appendChild(newHead);

  try {
    if (route === '/buckets') await renderBuckets(canvas);
    else if (route === '/nodes') await renderNodes(canvas);
    else if (route === '/activity') await renderActivity(canvas);
    else await renderOverview(canvas);
  } catch (e) {
    const p = el('section', 'panel');
    p.appendChild(el('p', null, 'view failed: ' + (e.message || e)));
    canvas.appendChild(p);
  }
}

async function detectAuthMode() {
  // Standalone-dev auto-detect: `/admin/v1/status` is a declarative `DepotApi`
  // row carrying `requires: [admin]`. With no operator token configured the
  // roles source runs dev-open (`open_dev`), so an anonymous caller is admitted
  // under the `public` principal and the body reports `auth_required: false` —
  // the only signal that the plane is open.
  //
  // With a token configured, the row refuses anonymously with `403` (the
  // `public` principal does not hold `admin`) and refuses a wrong or stale
  // bearer with `401` (`OperatorBearer` rejects it). `api()` clears the stored
  // token and re-opens the prompt for BOTH statuses (fail-closed), so the one
  // place that knows how a refusal is answered is `api()`.
  try {
    const r = await api('/admin/v1/status');
    const s = await r.json();
    auth.required = !!s.auth_required;
    auth.render();
    if (auth.required && !auth.get()) auth.showPrompt();
    else auth.hidePrompt();
  } catch (_) {
    auth.render();
  }
}

function initNav() {
  // Intercept the rail links so switching views does not reload the page.
  for (const a of document.querySelectorAll('[data-route]')) {
    a.addEventListener('click', (ev) => {
      ev.preventDefault();
      const route = a.getAttribute('data-route');
      if (location.pathname !== route) history.pushState({}, '', route);
      render();
    });
  }
  window.addEventListener('popstate', render);
}

function initAuthUi() {
  const openBtn = document.getElementById('auth-open');
  const clearBtn = document.getElementById('auth-clear');
  const saveBtn = document.getElementById('auth-save');
  const cancelBtn = document.getElementById('auth-cancel');
  const input = document.getElementById('auth-token-input');

  if (openBtn) openBtn.addEventListener('click', () => auth.showPrompt());
  if (clearBtn) clearBtn.addEventListener('click', () => {
    auth.set('');
    auth.render();
    live.close();
    live.connect();
  });
  if (saveBtn) saveBtn.addEventListener('click', () => {
    auth.set(input ? input.value.trim() : '');
    auth.hidePrompt();
    auth.render();
    // The ws URL carries the token, so a new one needs a fresh connection.
    live.close();
    live.backoff = 1000;
    live.connect();
    render();
  });
  if (cancelBtn) cancelBtn.addEventListener('click', () => auth.hidePrompt());
  if (input) input.addEventListener('keydown', (ev) => {
    if (ev.key === 'Enter') { ev.preventDefault(); if (saveBtn) saveBtn.click(); }
  });
}

async function boot() {
  initTheme();
  initAuthUi();
  initNav();
  auth.render();
  await detectAuthMode();
  await render();
  live.connect();
}

if (document.readyState === 'loading') {
  document.addEventListener('DOMContentLoaded', boot);
} else {
  boot();
}
