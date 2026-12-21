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

const ROUTES = ['/', '/buckets', '/routes', '/nodes', '/activity'];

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
    ['routes', '—'],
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
    values.routes.textContent = s.routing_rules === undefined || s.routing_rules === null ? '0' : s.routing_rules;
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
  const objHeadRow = document.createElement('thead');
  const objHtr = document.createElement('tr');
  for (const h of ['key', 'size', 'node', 'backend', 'routed by', 'payload kind', 'sha256', 'actions']) {
    objHtr.appendChild(el('th', null, h));
  }
  objHeadRow.appendChild(objHtr);
  const objBody = el('tbody');
  objTable.appendChild(objHeadRow);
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
  // Semantic payload kind: the client names what the payload *is* ("backup",
  // "media", "log"), never which storage plane is active — the live routing
  // rules decide the backend. Left empty, the bucket default applies.
  const kindField = el('div', 'field');
  kindField.appendChild(el('label', null, 'payload kind (optional)'));
  const kindInput = el('input');
  kindInput.type = 'text';
  kindInput.placeholder = 'backup';
  kindInput.autocomplete = 'off';
  kindInput.spellcheck = false;
  kindField.appendChild(kindInput);
  const upBtn = el('button', null, 'upload');
  upBtn.type = 'button';
  uploadRow.appendChild(fileField);
  uploadRow.appendChild(pickField);
  uploadRow.appendChild(kindField);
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
        td.colSpan = 8;
        tr.appendChild(td);
        objBody.appendChild(tr);
        return;
      }
      for (const o of data.objects) {
        const tr = document.createElement('tr');
        tr.appendChild(el('td', null, o.key));
        tr.appendChild(el('td', null, bytes(o.size)));
        tr.appendChild(el('td', null, o.node_id));
        tr.appendChild(el('td', null, o.backend || '—'));
        tr.appendChild(el('td', null, o.routed_by || '—'));
        tr.appendChild(el('td', null, o.payload_kind || '—'));
        tr.appendChild(el('td', null, String(o.sha256 || '').slice(0, 16) + '…'));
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
    // The payload kind is the client's *semantic* label for the bytes; it never
    // names a storage plane. Left empty, it is omitted so the bucket default
    // applies (the gateway's `UploadTicketReq.payload_kind` defaults to "").
    const payloadKind = kindInput.value.trim();
    try {
      const buf = await file.arrayBuffer();
      const digest = await crypto.subtle.digest('SHA-256', buf);
      const hex = Array.from(new Uint8Array(digest))
        .map((b) => b.toString(16).padStart(2, '0')).join('');
      const reqBody = {
        bucket: selected,
        key,
        size: buf.byteLength,
        sha256: hex,
        content_type: file.type || 'application/octet-stream',
      };
      if (payloadKind) reqBody.payload_kind = payloadKind;
      const ticket = await apiJson('/api/uploads', {
        method: 'POST',
        body: JSON.stringify(reqBody),
      });
      const put = await fetch(ticket.upload_url, {
        method: ticket.method || 'PUT',
        body: buf,
        headers: { 'Content-Type': file.type || 'application/octet-stream' },
      });
      if (!put.ok) throw new Error('node answered ' + put.status);
      const routed = ticket.matched_rule_id ? ` via rule ${ticket.matched_rule_id}` : '';
      const plane = ticket.backend ? ` → ${ticket.backend}` : '';
      toast(`uploaded ${key} (${bytes(buf.byteLength)})${plane}${routed}`, 'ok');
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

// ── View: routing (admin-configured payload routing) ────────────────────────
//
// The Routing tab fronts the six declarative `/admin/v1/routes*` rows of
// `DepotApi` (each carrying `requires: [admin]`):
//
//   GET    /admin/v1/routes             list every rule (ascending priority, then id)
//   POST   /admin/v1/routes             create a rule (201)
//   GET    /admin/v1/routes/{id}        one rule
//   PATCH  /admin/v1/routes/{id}        patch a rule (toggle, edit, clear a predicate)
//   DELETE /admin/v1/routes/{id}        delete a rule (204)
//   POST   /admin/v1/routes/explain     dry-run: which rule wins for one upload
//
// A rule decouples a client's *semantic* `payload_kind` from whichever storage
// plane is currently active: the operator pins `backend` / `storage_class` and
// optionally `preferred_node`, and uploads are routed live without the client
// ever naming a backend. Everything below is createElement + textContent only.

const BACKEND_VALUES = ['local', 'mount', 'object'];
const STORAGE_CLASS_VALUES = ['hot', 'warm', 'cold'];

function fieldText(labelText, placeholder, value) {
  const f = el('div', 'field');
  f.appendChild(el('label', null, labelText));
  const input = el('input');
  input.type = 'text';
  input.autocomplete = 'off';
  input.spellcheck = false;
  if (placeholder !== undefined && placeholder !== null) input.placeholder = String(placeholder);
  if (value !== undefined && value !== null && value !== '') input.value = String(value);
  f.appendChild(input);
  return { field: f, input };
}

function fieldNumber(labelText, value) {
  const f = el('div', 'field');
  f.appendChild(el('label', null, labelText));
  const input = el('input');
  input.type = 'number';
  input.autocomplete = 'off';
  if (value !== undefined && value !== null && value !== '') input.value = String(value);
  f.appendChild(input);
  return { field: f, input };
}

function fieldSelect(labelText, values, value, blankLabel) {
  const f = el('div', 'field');
  f.appendChild(el('label', null, labelText));
  const sel = document.createElement('select');
  if (blankLabel !== undefined) {
    const o = document.createElement('option');
    o.value = '';
    o.textContent = blankLabel;
    sel.appendChild(o);
  }
  for (const v of values) {
    const o = document.createElement('option');
    o.value = v;
    o.textContent = v;
    sel.appendChild(o);
  }
  if (value !== undefined && value !== null && value !== '') sel.value = String(value);
  else if (blankLabel !== undefined) sel.value = '';
  f.appendChild(sel);
  return { field: f, sel };
}

function fieldCheck(labelText, checked) {
  const f = el('div', 'field');
  f.appendChild(el('label', null, labelText));
  const box = document.createElement('input');
  box.type = 'checkbox';
  box.checked = !!checked;
  f.appendChild(box);
  return { field: f, box };
}

// Compact predicate summary for the rules table: only the predicates the rule
// actually constrains, or "any" when the rule matches every upload.
function predicateSummary(r) {
  const parts = [];
  if (r.bucket) parts.push('bucket=' + r.bucket);
  if (r.key_prefix) parts.push('key=' + r.key_prefix + '*');
  if (r.content_type_prefix) parts.push('ct=' + r.content_type_prefix + '*');
  if (r.payload_kind) parts.push('kind=' + r.payload_kind);
  const min = Number(r.min_size) || 0;
  const max = Number(r.max_size) || 0;
  if (min > 0 || max > 0) {
    if (max > 0) parts.push(`${bytes(min)}..${bytes(max)}`);
    else parts.push(`>= ${bytes(min)}`);
  }
  return parts.length ? parts.join(' · ') : 'any';
}

// Compact target-plane summary: backend / storage class, plus the pinned node
// when the rule names one.
function targetSummary(r) {
  let s = (r.backend || 'local') + ' / ' + (r.storage_class || 'hot');
  if (r.preferred_node) s += ' @ ' + r.preferred_node;
  return s;
}

async function renderRouting(canvas) {
  setTitle('routing');

  // ── Panel 1: the live rule table ─────────────────────────────────────────
  const rulesPanel = el('section', 'panel');
  const rulesHead = el('div', 'panel-head');
  rulesHead.appendChild(el('div', 'panel-title', 'active routing rules'));
  const rulesNote = el('span', 'view-note', '');
  rulesHead.appendChild(rulesNote);
  const refreshBtn = el('button', 'ghost tiny', 'refresh');
  refreshBtn.type = 'button';
  rulesHead.appendChild(refreshBtn);
  const rulesTable = el('table', 'data');
  const rulesThead = document.createElement('thead');
  const rulesHtr = document.createElement('tr');
  for (const h of ['priority', 'rule', 'match predicates', 'target plane', 'state', 'actions']) {
    rulesHtr.appendChild(el('th', null, h));
  }
  rulesThead.appendChild(rulesHtr);
  const rulesBody = document.createElement('tbody');
  rulesTable.appendChild(rulesThead);
  rulesTable.appendChild(rulesBody);
  rulesPanel.appendChild(rulesHead);
  rulesPanel.appendChild(document.createElement('hr')).className = 'panel-rule';
  rulesPanel.appendChild(rulesTable);

  // ── Panel 2: new routing rule ────────────────────────────────────────────
  const newPanel = el('section', 'panel');
  newPanel.appendChild(el('div', 'panel-title', 'new routing rule'));
  const newForm = el('div', 'form-row');
  const fId = fieldText('rule id', 'backup-to-mount', '');
  const fName = fieldText('name', 'backups → mount', '');
  const fPrio = fieldNumber('priority (1..10)', '5');
  const fBucket = fieldText('bucket (optional)', 'media', '');
  const fKey = fieldText('key prefix (optional)', 'backups/', '');
  const fCt = fieldText('content-type prefix (optional)', 'application/x-tar', '');
  const fKind = fieldText('payload kind (optional)', 'backup', '');
  const fMin = fieldNumber('min size (bytes, optional)', '0');
  const fMax = fieldNumber('max size (bytes, optional)', '0');
  const fBackend = fieldSelect('backend', BACKEND_VALUES, 'local', null);
  const fClass = fieldSelect('storage class', STORAGE_CLASS_VALUES, 'hot', null);
  const fNode = fieldText('preferred node (optional)', 'node-1', '');
  const fEnabled = fieldCheck('enabled', true);
  const createBtn = el('button', null, 'create rule');
  createBtn.type = 'button';
  for (const f of [fId, fName, fPrio, fBucket, fKey, fCt, fKind, fMin, fMax,
                   fBackend, fClass, fNode, fEnabled]) {
    newForm.appendChild(f.field);
  }
  newForm.appendChild(createBtn);
  newPanel.appendChild(newForm);

  // ── Panel 3: explain dry-run ─────────────────────────────────────────────
  const explainPanel = el('section', 'panel');
  explainPanel.appendChild(el('div', 'panel-title', 'explain route (dry-run)'));
  const explainForm = el('div', 'form-row');
  const fXBucket = fieldText('bucket', 'media', '');
  const fXKey = fieldText('key (optional)', 'backups/daily.tar', '');
  const fXSize = fieldNumber('size (bytes, optional)', '0');
  const fXCt = fieldText('content type (optional)', 'application/octet-stream', '');
  const fXKind = fieldText('payload kind (optional)', 'backup', '');
  const explainBtn = el('button', null, 'explain');
  explainBtn.type = 'button';
  for (const f of [fXBucket, fXKey, fXSize, fXCt, fXKind]) explainForm.appendChild(f.field);
  explainForm.appendChild(explainBtn);
  explainPanel.appendChild(explainForm);
  explainPanel.appendChild(document.createElement('hr')).className = 'panel-rule';
  const explainOut = el('div', null);
  explainOut.appendChild(el('span', 'badge quiet', 'not evaluated'));
  explainPanel.appendChild(explainOut);

  mount(canvas, rulesPanel, newPanel, explainPanel);

  function numberOrZero(input) {
    const raw = String(input.value || '').trim();
    if (raw === '') return 0;
    const n = Number(raw);
    return Number.isFinite(n) ? Math.trunc(n) : 0;
  }

  // Toggle a rule's enabled flag: a `{id, enabled}` PATCH against the row.
  async function toggleRule(r) {
    try {
      await apiJson('/admin/v1/routes/' + encodeURIComponent(r.id), {
        method: 'PATCH',
        body: JSON.stringify({ id: r.id, enabled: !r.enabled }),
      });
      toast(`rule ${r.id} ${!r.enabled ? 'enabled' : 'disabled'}`, 'ok');
      await loadRules();
    } catch (e) { toast('toggle rule failed: ' + e.message, 'bad'); }
  }

  async function deleteRule(r) {
    try {
      await apiJson('/admin/v1/routes/' + encodeURIComponent(r.id), { method: 'DELETE' });
      toast(`deleted rule ${r.id}`, 'ok');
      await loadRules();
    } catch (e) { toast('delete rule failed: ' + e.message, 'bad'); }
  }

  // Inline edit row: the gateway's `PatchRoutingRule` carries every field as an
  // optional (`x?: T`), so the row is prefilled with the rule's current values
  // and the patch carries the whole record: changing a value edits it, and
  // emptying a predicate field clears it (the empty string is a real PATCH,
  // not "unchanged").
  function toggleEdit(ruleRow, r) {
    const next = ruleRow.nextElementSibling;
    if (next && next.dataset && next.dataset.editRow === r.id) { next.remove(); return; }
    const tr = document.createElement('tr');
    tr.dataset.editRow = r.id;
    const td = el('td');
    td.colSpan = 6;
    const form = el('div', 'form-row');
    const eName = fieldText('name', '', r.name || '');
    const ePrio = fieldNumber('priority (1..10)', r.priority);
    const eBucket = fieldText('bucket', '', r.bucket || '');
    const eKey = fieldText('key prefix', '', r.key_prefix || '');
    const eCt = fieldText('content-type prefix', '', r.content_type_prefix || '');
    const eKind = fieldText('payload kind', '', r.payload_kind || '');
    const eMin = fieldNumber('min size (bytes)', r.min_size || 0);
    const eMax = fieldNumber('max size (bytes)', r.max_size || 0);
    const eBackend = fieldSelect('backend', BACKEND_VALUES, r.backend || 'local', null);
    const eClass = fieldSelect('storage class', STORAGE_CLASS_VALUES, r.storage_class || 'hot', null);
    const eNode = fieldText('preferred node', '', r.preferred_node || '');
    const eEnabled = fieldCheck('enabled', r.enabled);
    const applyBtn = el('button', null, 'apply patch');
    applyBtn.type = 'button';
    applyBtn.addEventListener('click', async () => {
      const body = {
        id: r.id,
        name: eName.input.value.trim(),
        priority: numberOrZero(ePrio.input) || 1,
        enabled: !!eEnabled.box.checked,
        bucket: eBucket.input.value.trim(),
        key_prefix: eKey.input.value.trim(),
        content_type_prefix: eCt.input.value.trim(),
        payload_kind: eKind.input.value.trim(),
        min_size: numberOrZero(eMin.input),
        max_size: numberOrZero(eMax.input),
        backend: eBackend.sel.value,
        storage_class: eClass.sel.value,
        preferred_node: eNode.input.value.trim(),
      };
      try {
        await apiJson('/admin/v1/routes/' + encodeURIComponent(r.id), {
          method: 'PATCH',
          body: JSON.stringify(body),
        });
        toast(`patched rule ${r.id}`, 'ok');
        await loadRules();
      } catch (e) { toast('patch rule failed: ' + e.message, 'bad'); }
    });
    for (const f of [eName, ePrio, eBucket, eKey, eCt, eKind, eMin, eMax,
                     eBackend, eClass, eNode, eEnabled]) {
      form.appendChild(f.field);
    }
    form.appendChild(applyBtn);
    td.appendChild(form);
    tr.appendChild(td);
    ruleRow.parentNode.insertBefore(tr, ruleRow.nextSibling);
  }

  async function loadRules() {
    try {
      const data = await apiJson('/admin/v1/routes');
      clear(rulesBody);
      const rules = data.rules || [];
      rulesNote.textContent = `${data.total === undefined ? rules.length : data.total} rule(s)`;
      if (rules.length === 0) {
        const tr = document.createElement('tr');
        const td = el('td', 'table-empty', 'no routing rules — every upload takes its bucket default');
        td.colSpan = 6;
        tr.appendChild(td);
        rulesBody.appendChild(tr);
        return;
      }
      for (const r of rules) {
        const tr = document.createElement('tr');
        tr.appendChild(el('td', null, r.priority));
        const nameTd = el('td');
        nameTd.appendChild(el('div', null, r.id));
        if (r.name) nameTd.appendChild(el('div', 'view-note', r.name));
        tr.appendChild(nameTd);
        tr.appendChild(el('td', null, predicateSummary(r)));
        tr.appendChild(el('td', null, targetSummary(r)));
        const stateTd = el('td');
        stateTd.appendChild(el('span', 'badge ' + (r.enabled ? 'ok' : 'quiet'), r.enabled ? 'enabled' : 'disabled'));
        tr.appendChild(stateTd);
        const actTd = el('td');
        const togBtn = el('button', 'ghost tiny', r.enabled ? 'disable' : 'enable');
        togBtn.type = 'button';
        togBtn.addEventListener('click', () => toggleRule(r));
        const editBtn = el('button', 'ghost tiny', 'edit');
        editBtn.type = 'button';
        editBtn.addEventListener('click', () => toggleEdit(tr, r));
        const delBtn = el('button', 'danger tiny', 'delete');
        delBtn.type = 'button';
        delBtn.addEventListener('click', () => deleteRule(r));
        actTd.appendChild(togBtn);
        actTd.appendChild(document.createTextNode(' '));
        actTd.appendChild(editBtn);
        actTd.appendChild(document.createTextNode(' '));
        actTd.appendChild(delBtn);
        tr.appendChild(actTd);
        rulesBody.appendChild(tr);
      }
    } catch (e) {
      clear(rulesBody);
      const tr = document.createElement('tr');
      const td = el('td', 'table-empty', 'routes unavailable: ' + (e.message || e));
      td.colSpan = 6;
      tr.appendChild(td);
      rulesBody.appendChild(tr);
    }
  }

  createBtn.addEventListener('click', async () => {
    const id = fId.input.value.trim();
    if (!id) { toast('rule id required', 'bad'); return; }
    const prio = numberOrZero(fPrio.input) || 5;
    const body = {
      id,
      name: fName.input.value.trim(),
      priority: prio,
      enabled: !!fEnabled.box.checked,
      bucket: fBucket.input.value.trim(),
      key_prefix: fKey.input.value.trim(),
      content_type_prefix: fCt.input.value.trim(),
      payload_kind: fKind.input.value.trim(),
      min_size: numberOrZero(fMin.input),
      max_size: numberOrZero(fMax.input),
      backend: fBackend.sel.value,
      storage_class: fClass.sel.value,
      preferred_node: fNode.input.value.trim(),
    };
    try {
      await apiJson('/admin/v1/routes', { method: 'POST', body: JSON.stringify(body) });
      fId.input.value = '';
      fName.input.value = '';
      toast(`created rule ${id}`, 'ok');
      await loadRules();
    } catch (e) { toast('create rule failed: ' + e.message, 'bad'); }
  });

  explainBtn.addEventListener('click', async () => {
    const bucket = fXBucket.input.value.trim();
    if (!bucket) { toast('bucket required for explain', 'bad'); return; }
    const body = {
      bucket,
      key: fXKey.input.value.trim(),
      size: numberOrZero(fXSize.input),
      content_type: fXCt.input.value.trim() || 'application/octet-stream',
      payload_kind: fXKind.input.value.trim(),
    };
    try {
      const d = await apiJson('/admin/v1/routes/explain', {
        method: 'POST',
        body: JSON.stringify(body),
      });
      clear(explainOut);
      const head = el('div', 'form-row');
      const status = el('span', 'badge ' + (d.matched ? 'ok' : 'quiet'),
        d.matched ? 'matched' : 'bucket default');
      head.appendChild(status);
      if (d.matched) {
        head.appendChild(el('span', 'badge info', `rule ${d.rule_id || '—'}`));
        if (d.rule_name) head.appendChild(el('span', null, d.rule_name));
        head.appendChild(el('span', null, `priority ${d.priority}`));
      } else {
        head.appendChild(el('span', null, 'no rule matched — the bucket default applies'));
      }
      explainOut.appendChild(head);
      const rows = el('table', 'data');
      const tb = document.createElement('tbody');
      const lines = [
        ['matched', d.matched ? 'true' : 'false'],
        ['rule id', d.matched ? (d.rule_id || '—') : '—'],
        ['rule name', d.matched ? (d.rule_name || '—') : '—'],
        ['priority', d.matched ? String(d.priority) : '—'],
        ['backend', d.backend || '—'],
        ['storage class', d.storage_class || '—'],
        ['preferred node', d.preferred_node || '—'],
        ['reason', d.reason || '—'],
      ];
      for (const [k, v] of lines) {
        const tr = document.createElement('tr');
        tr.appendChild(el('td', null, k));
        tr.appendChild(el('td', null, v));
        tb.appendChild(tr);
      }
      rows.appendChild(tb);
      explainOut.appendChild(rows);
    } catch (e) {
      clear(explainOut);
      explainOut.appendChild(el('span', 'badge bad', 'explain failed: ' + (e.message || e)));
    }
  });

  refreshBtn.addEventListener('click', loadRules);
  await loadRules();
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
                   'multipart_created', 'multipart_aborted',
                   'route_created', 'route_patched', 'route_deleted']) {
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
      : entry.kind === 'deleted' || entry.kind === 'bucket_deleted' || entry.kind === 'route_deleted' ? 'bad'
      : entry.kind.startsWith('multipart') || entry.kind.startsWith('route_') ? 'info' : 'warn';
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
    else if (route === '/routes') await renderRouting(canvas);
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
