// HashVPN license worker: redemption codes + admin page, KV-backed.
//
// KV layout:
//   code:{CODE}   -> { duration_sec|null, max_uses|null, note,
//                      created_at, used, disabled }
//   lic:{CODE}    -> [{ license_id, device, used_at, revoked }]
//   licid:{UUID}  -> CODE
//   file:{type}:meta -> { size, chunks, name, updated_at }
//   file:{type}:{i}  -> 20 MiB chunk i of the release binary
//   file:{type}:up:{i}-> staged upload part (raw body, ≤8 MiB each)
//   version           -> raw JSON text served at /version.json
//
// Release files live in KV (chunked because a value caps at 25 MiB).
// Uploads are staged part-by-part because Workers caps request bodies
// (~100 MB) below our APK size. GET /dl/{windows|android} streams the
// assembled file back with Range support for resume downloads.
//
// Semantics:
//   - duration_sec null = permanent. Expiry is computed at check time
//     as used_at + CURRENT code duration, so admin edits apply to all
//     licenses of that code immediately.
//   - max_uses null = unlimited; otherwise caps distinct devices that
//     can hold a license for the code. Re-redeeming from the same
//     device returns the existing license without consuming a use.

const CODE_CHARSET = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';

// Master codes: not stored in KV ahead of time — the first redeem
// self-provisions a permanent, unlimited record so it flows through
// the normal license/check/revoke/admin machinery. Compared against
// the normalized (uppercased) code.
const MASTER_CODES = new Set(['CB_X2_JUN_123']);

function json(data, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: {
      'content-type': 'application/json; charset=utf-8',
      'access-control-allow-origin': '*',
      'cache-control': 'no-store',
    },
  });
}

function norm(code) {
  return String(code || '').trim().toUpperCase();
}

function genCode(prefix) {
  const groups = [];
  for (let g = 0; g < 2; g++) {
    let s = '';
    for (let i = 0; i < 4; i++) {
      s += CODE_CHARSET[crypto.getRandomValues(new Uint8Array(1))[0] % CODE_CHARSET.length];
    }
    groups.push(s);
  }
  return `${prefix}-${groups[0]}-${groups[1]}`;
}

async function readJson(kv, key) {
  try { return await kv.get(key, 'json'); } catch { return null; }
}

// lic:{CODE} is an array in the current schema, but records written by
// the first version stored a single object — normalize both.
async function readLics(kv, key) {
  const v = await readJson(kv, key);
  if (Array.isArray(v)) return v;
  return v ? [v] : [];
}

function expiresAt(lic, rec) {
  return rec.duration_sec == null ? null : lic.used_at + rec.duration_sec * 1000;
}

async function redeem(request, env) {
  let body;
  try { body = await request.json(); } catch { return json({ ok: false, error: 'bad_request' }, 400); }
  const code = norm(body.code);
  if (!code) return json({ ok: false, error: 'invalid_code' });

  let rec = await readJson(env.CODES, 'code:' + code);
  if (!rec && MASTER_CODES.has(code)) {
    rec = {
      duration_sec: null, max_uses: null, note: 'master',
      created_at: Date.now(), used: false,
    };
    await env.CODES.put('code:' + code, JSON.stringify(rec));
  }
  if (!rec) return json({ ok: false, error: 'invalid_code' });
  if (rec.disabled) return json({ ok: false, error: 'disabled' });

  const device = String(body.device || '').slice(0, 128);
  const licKey = 'lic:' + code;
  let lics = await readLics(env.CODES, licKey);
  const now = Date.now();

  // Same device re-redeeming returns its existing license (reinstall
  // recovery) — does not consume another use.
  let lic = device ? lics.find((l) => l.device === device) : null;

  if (!lic) {
    if (rec.max_uses != null && lics.length >= rec.max_uses) {
      return json({ ok: false, error: 'max_uses' });
    }
    lic = {
      license_id: crypto.randomUUID(),
      device,
      used_at: now,
      revoked: false,
    };
    lics.push(lic);
    await env.CODES.put(licKey, JSON.stringify(lics));
    await env.CODES.put('licid:' + lic.license_id, code);
    rec.uses = lics.length;
    await env.CODES.put('code:' + code, JSON.stringify(rec));
  }

  if (lic.revoked) return json({ ok: false, error: 'revoked' });
  return json({
    ok: true,
    license_id: lic.license_id,
    expires_at: expiresAt(lic, rec),
    duration_sec: rec.duration_sec ?? null,
    uses: lics.length,
    max_uses: rec.max_uses ?? null,
  });
}

async function check(request, env) {
  let body;
  try { body = await request.json(); } catch { return json({ ok: false, error: 'bad_request' }, 400); }
  const licId = String(body.license_id || '');
  if (!licId) return json({ ok: false, error: 'bad_request' }, 400);

  const code = await env.CODES.get('licid:' + licId);
  if (!code) return json({ ok: true, active: false, expires_at: null });
  const rec = await readJson(env.CODES, 'code:' + code);
  const lics = await readLics(env.CODES, 'lic:' + code);
  const lic = lics.find((l) => l.license_id === licId);
  if (!rec || !lic) return json({ ok: true, active: false, expires_at: null });

  const now = Date.now();
  const exp = expiresAt(lic, rec);
  const active = !lic.revoked && !rec.disabled && (exp == null || exp > now);
  return json({ ok: true, active, expires_at: exp, revoked: lic.revoked });
}

function authorized(request, env) {
  const h = request.headers.get('authorization') || '';
  return env.ADMIN_KEY && h === 'Bearer ' + env.ADMIN_KEY;
}

// File types: windows zip + android APKs split per ABI (a universal
// APK is ~200MB — too big for one KV assembly inside a Worker).
const FILE_TYPE_RE = '(windows|android(?:-(?:arm64-v8a|armeabi-v7a|x86_64))?)';
const FILE_RE = new RegExp(`^${FILE_TYPE_RE}$`);
// 8 MiB — same size CI uses for staged upload parts, so finalize can
// store each part as a file chunk directly with ~zero extra memory.
const FILE_CHUNK = 8 * 1024 * 1024;
const LEGACY_CHUNK = 20 * 1024 * 1024; // files stored before the change

function fileContentType(type) {
  if (type === 'windows') return 'application/zip';
  if (type.startsWith('android')) return 'application/vnd.android.package-archive';
  return 'application/octet-stream';
}

async function storeFile(env, type, bytes, name) {
  const chunks = Math.ceil(bytes.length / FILE_CHUNK);
  // Remove stale chunks from a previous larger upload.
  const old = await readJson(env.CODES, `file:${type}:meta`);
  if (old) {
    for (let i = chunks; i < old.chunks; i++) {
      await env.CODES.delete(`file:${type}:${i}`);
    }
  }
  for (let i = 0; i < chunks; i++) {
    const part = bytes.slice(i * FILE_CHUNK, Math.min((i + 1) * FILE_CHUNK, bytes.length));
    await env.CODES.put(`file:${type}:${i}`, part.buffer);
  }
  await env.CODES.put(`file:${type}:meta`, JSON.stringify({
    size: bytes.length,
    chunks,
    chunk_size: FILE_CHUNK,
    name: name || type,
    updated_at: Date.now(),
  }));
  return { ok: true, size: bytes.length, chunks };
}

async function putFile(env, type, request) {
  const buf = await request.arrayBuffer();
  if (buf.byteLength === 0) return json({ ok: false, error: 'empty' }, 400);
  return json(await storeFile(env, type, new Uint8Array(buf),
    request.headers.get('x-file-name') || type));
}

// Staged multipart upload: PUT .../files/{type}/part/{i} stores one
// raw chunk under file:{type}:up:{i}; POST .../finalize?n=N assembles
// parts 0..N-1 in order, stores the file, and deletes the staging keys.
async function putFilePart(env, type, index, request) {
  const buf = await request.arrayBuffer();
  if (buf.byteLength === 0 || buf.byteLength > FILE_CHUNK) {
    return json({ ok: false, error: 'bad_part_size' }, 400);
  }
  await env.CODES.put(`file:${type}:up:${index}`, buf);
  return json({ ok: true, index, size: buf.byteLength });
}

// Parts 0..n-2 must be exactly FILE_CHUNK bytes (CI uses `split -b`),
// the last may be smaller. Each part becomes a file chunk directly —
// no full-file assembly, so even ~200MB files stay under the Worker
// memory limit.
async function finalizeFile(request, env, type) {
  const n = parseInt(new URL(request.url).searchParams.get('n') || '0');
  if (!n || n > 100000) return json({ ok: false, error: 'bad_n' }, 400);
  const name = request.headers.get('x-file-name') || type;
  let total = 0;
  for (let i = 0; i < n; i++) {
    const buf = await env.CODES.get(`file:${type}:up:${i}`, 'arrayBuffer');
    if (!buf) return json({ ok: false, error: `missing_part_${i}` }, 400);
    const last = i === n - 1;
    if ((!last && buf.byteLength !== FILE_CHUNK) ||
        (last && (buf.byteLength === 0 || buf.byteLength > FILE_CHUNK))) {
      return json({ ok: false, error: `bad_part_${i}` }, 400);
    }
    // Move the part into place as file chunk i (same ArrayBuffer).
    await env.CODES.put(`file:${type}:${i}`, buf);
    await env.CODES.delete(`file:${type}:up:${i}`);
    total += buf.byteLength;
  }
  // Drop chunks left over from a previous larger upload.
  const old = await readJson(env.CODES, `file:${type}:meta`);
  if (old && old.chunks > n) {
    for (let i = n; i < old.chunks; i++) {
      await env.CODES.delete(`file:${type}:${i}`);
    }
  }
  await env.CODES.put(`file:${type}:meta`, JSON.stringify({
    size: total, chunks: n, chunk_size: FILE_CHUNK,
    name, updated_at: Date.now(),
  }));
  return json({ ok: true, size: total, chunks: n });
}

async function getFileMeta(env, type) {
  if (!FILE_RE.test(type)) return null;
  const meta = await readJson(env.CODES, `file:${type}:meta`);
  return meta || null;
}

async function serveFile(request, env, type) {
  const meta = await getFileMeta(env, type);
  if (!meta) return new Response('not found', { status: 404 });
  const chunkSize = meta.chunk_size || LEGACY_CHUNK;
  const size = meta.size;
  let start = 0;
  let end = size - 1;
  let status = 200;
  const range = request.headers.get('range');
  if (range) {
    const m = /^bytes=(\d*)-(\d*)$/.exec(range.trim());
    if (m && (m[1] !== '' || m[2] !== '')) {
      if (m[1] === '') {
        const n = parseInt(m[2]);
        start = Math.max(0, size - n);
      } else {
        start = parseInt(m[1]);
        end = m[2] === '' ? size - 1 : Math.min(parseInt(m[2]), size - 1);
      }
      if (start > end || start >= size) {
        return new Response(null, {
          status: 416,
          headers: { 'content-range': `bytes */${size}` },
        });
      }
      status = 206;
    }
  }
  const firstChunk = Math.floor(start / chunkSize);
  const lastChunk = Math.floor(end / chunkSize);
  const headers = {
    'content-type': fileContentType(type),
    'content-length': String(end - start + 1),
    'accept-ranges': 'bytes',
    'cache-control': 'public, max-age=300',
  };
  if (status === 206) {
    headers['content-range'] = `bytes ${start}-${end}/${meta.size}`;
  }
  // Stream chunk-by-chunk — never hold the whole file in memory
  // (a 65MB APK would otherwise blow the 128MB Worker limit → 1102).
  const stream = new ReadableStream({
    async start(controller) {
      try {
        for (let i = firstChunk; i <= lastChunk; i++) {
          const buf = await env.CODES.get(`file:${type}:${i}`, 'arrayBuffer');
          if (!buf) throw new Error('missing chunk ' + i);
          const bytes = new Uint8Array(buf);
          const cStart = Math.max(start, i * chunkSize);
          const cEnd = Math.min(end + 1, i * chunkSize + bytes.length);
          controller.enqueue(bytes.subarray(cStart - i * chunkSize,
            cEnd - i * chunkSize));
        }
        controller.close();
      } catch (e) {
        controller.error(e);
      }
    },
  });
  return new Response(stream, { status, headers });
}

async function admin(request, env, path) {
  if (!authorized(request, env)) return json({ ok: false, error: 'unauthorized' }, 401);

  // PUT /api/admin/files/{windows|android}/part/{i} — staged upload
  // chunk (raw body ≤16 MiB), assembled by .../finalize?n=N.
  const pm = path.match(new RegExp('^/api/admin/files/' + FILE_TYPE_RE + '/part/(\\d+)$'));
  if (pm) {
    if (request.method === 'PUT' || request.method === 'POST') {
      return await putFilePart(env, pm[1], parseInt(pm[2]), request);
    }
    return json({ ok: false, error: 'method' }, 405);
  }
  const fz = path.match(new RegExp('^/api/admin/files/' + FILE_TYPE_RE + '/finalize$'));
  if (fz) {
    if (request.method === 'POST') return await finalizeFile(request, env, fz[1]);
    return json({ ok: false, error: 'method' }, 405);
  }

  // PUT /api/admin/files/{windows|android} — raw body upload (small files).
  const fm = path.match(new RegExp('^/api/admin/files/' + FILE_TYPE_RE + '$'));
  if (fm) {
    if (request.method === 'PUT' || request.method === 'POST') {
      return await putFile(env, fm[1], request);
    }
    if (request.method === 'GET') {
      const meta = await getFileMeta(env, fm[1]);
      return meta ? json({ ok: true, ...meta }) : json({ ok: false, error: 'not_found' }, 404);
    }
    if (request.method === 'DELETE') {
      const meta = await getFileMeta(env, fm[1]);
      if (meta) {
        for (let i = 0; i < meta.chunks; i++) {
          await env.CODES.delete(`file:${fm[1]}:${i}`);
        }
        await env.CODES.delete(`file:${fm[1]}:meta`);
      }
      // Also drop any aborted staged-upload parts.
      let cursor;
      do {
        const list = await env.CODES.list({ prefix: `file:${fm[1]}:up:`, cursor });
        for (const k of list.keys) await env.CODES.delete(k.name);
        cursor = list.list_complete ? undefined : list.cursor;
      } while (cursor);
      return json({ ok: true });
    }
    return json({ ok: false, error: 'method' }, 405);
  }

  // PUT /api/admin/version — store version.json (raw JSON body).
  if (path === '/api/admin/version') {
    if (request.method === 'PUT' || request.method === 'POST') {
      const text = await request.text();
      try { JSON.parse(text); } catch { return json({ ok: false, error: 'bad_json' }, 400); }
      await env.CODES.put('version', text);
      return json({ ok: true });
    }
    if (request.method === 'GET') {
      const v = await env.CODES.get('version');
      return v ? new Response(v, { headers: { 'content-type': 'application/json' } })
               : json({ ok: false, error: 'not_found' }, 404);
    }
    return json({ ok: false, error: 'method' }, 405);
  }

  // GET /api/admin/codes
  if (path === '/api/admin/codes' && request.method === 'GET') {
    const out = [];
    let cursor;
    do {
      const list = await env.CODES.list({ prefix: 'code:', cursor });
      for (const k of list.keys) {
        const code = k.name.slice(5);
        const rec = await readJson(env.CODES, 'code:' + code);
        const lics = await readLics(env.CODES, 'lic:' + code);
        out.push({
          code,
          duration_sec: rec?.duration_sec ?? null,
          max_uses: rec?.max_uses ?? null,
          note: rec?.note || '',
          created_at: rec?.created_at || 0,
          used: !!rec?.used,
          disabled: !!rec?.disabled,
          uses: lics.length,
          licenses: lics.map((l) => ({
            expires_at: expiresAt(l, rec || {}),
            revoked: l.revoked,
            device: l.device,
            used_at: l.used_at,
          })),
        });
      }
      cursor = list.list_complete ? undefined : list.cursor;
    } while (cursor);
    out.sort((a, b) => b.created_at - a.created_at);
    return json({ ok: true, codes: out });
  }

  // POST /api/admin/codes {count, duration_days|null, max_uses|null,
  //                        prefix?, note?}
  if (path === '/api/admin/codes' && request.method === 'POST') {
    let body;
    try { body = await request.json(); } catch { return json({ ok: false, error: 'bad_request' }, 400); }
    const count = Math.min(Math.max(parseInt(body.count) || 1, 1), 500);
    const days = body.duration_days;
    const durationSec = (days === null || days === undefined || days === '')
      ? null
      : Math.round(parseFloat(days) * 86400);
    if (durationSec !== null && (!isFinite(durationSec) || durationSec <= 0)) {
      return json({ ok: false, error: 'bad_duration' }, 400);
    }
    let maxUses = null;
    if (body.max_uses !== null && body.max_uses !== undefined && body.max_uses !== '') {
      maxUses = parseInt(body.max_uses);
      if (!isFinite(maxUses) || maxUses < 1) {
        return json({ ok: false, error: 'bad_max_uses' }, 400);
      }
    }
    const prefix = norm(body.prefix) || 'HV';
    const note = String(body.note || '').slice(0, 200);
    const codes = [];
    const now = Date.now();
    for (let i = 0; i < count; i++) {
      const code = genCode(prefix);
      await env.CODES.put('code:' + code, JSON.stringify({
        duration_sec: durationSec, max_uses: maxUses,
        note, created_at: now, used: false,
      }));
      codes.push(code);
    }
    return json({ ok: true, codes });
  }

  // POST /api/admin/codes/{code}/config {duration_days?, max_uses?}
  //   absent field = keep, null = unlimited, number = set
  const cfg = path.match(/^\/api\/admin\/codes\/([A-Z0-9-]+)\/config$/);
  if (cfg && request.method === 'POST') {
    const code = cfg[1];
    const rec = await readJson(env.CODES, 'code:' + code);
    if (!rec) return json({ ok: false, error: 'not_found' }, 404);
    let body;
    try { body = await request.json(); } catch { return json({ ok: false, error: 'bad_request' }, 400); }
    if ('duration_days' in body) {
      const d = body.duration_days;
      rec.duration_sec = (d === null || d === '')
        ? null
        : Math.round(parseFloat(d) * 86400);
      if (rec.duration_sec !== null && (!isFinite(rec.duration_sec) || rec.duration_sec <= 0)) {
        return json({ ok: false, error: 'bad_duration' }, 400);
      }
    }
    if ('max_uses' in body) {
      const m = body.max_uses;
      rec.max_uses = (m === null || m === '') ? null : parseInt(m);
      if (rec.max_uses !== null && (!isFinite(rec.max_uses) || rec.max_uses < 1)) {
        return json({ ok: false, error: 'bad_max_uses' }, 400);
      }
    }
    await env.CODES.put('code:' + code, JSON.stringify(rec));
    return json({ ok: true, duration_sec: rec.duration_sec, max_uses: rec.max_uses });
  }

  // DELETE /api/admin/codes/{code} or POST .../revoke|enable
  const m = path.match(/^\/api\/admin\/codes\/([A-Z0-9-]+)(\/(revoke|enable))?$/);
  if (m) {
    const code = m[1];
    const action = m[3];
    const codeKey = 'code:' + code;
    const rec = await readJson(env.CODES, codeKey);
    if (!rec) return json({ ok: false, error: 'not_found' }, 404);

    if (request.method === 'DELETE' && !action) {
      const lics = await readLics(env.CODES, 'lic:' + code);
      await env.CODES.delete(codeKey);
      await env.CODES.delete('lic:' + code);
      for (const l of lics) await env.CODES.delete('licid:' + l.license_id);
      return json({ ok: true });
    }
    if (request.method === 'POST' && action === 'revoke') {
      // Disable the code and revoke every license it issued.
      rec.disabled = true;
      await env.CODES.put(codeKey, JSON.stringify(rec));
      const lics = await readLics(env.CODES, 'lic:' + code);
      for (const l of lics) l.revoked = true;
      if (lics.length) await env.CODES.put('lic:' + code, JSON.stringify(lics));
      return json({ ok: true });
    }
    if (request.method === 'POST' && action === 'enable') {
      rec.disabled = false;
      await env.CODES.put(codeKey, JSON.stringify(rec));
      const lics = await readLics(env.CODES, 'lic:' + code);
      for (const l of lics) l.revoked = false;
      if (lics.length) await env.CODES.put('lic:' + code, JSON.stringify(lics));
      return json({ ok: true });
    }
  }

  return json({ ok: false, error: 'not_found' }, 404);
}

const ADMIN_HTML = `<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>HashVPN 兑换码管理</title>
<style>
body{font-family:system-ui,sans-serif;max-width:1100px;margin:2rem auto;padding:0 1rem;color:#222}
h1{font-size:1.4rem}table{width:100%;border-collapse:collapse;font-size:.85rem}
td,th{border-bottom:1px solid #ddd;padding:.4rem .5rem;text-align:left}
input,select,button{padding:.35rem .55rem;margin:.15rem;font-size:.85rem}
button{cursor:pointer}.ok{color:#16a34a}.bad{color:#dc2626}.mut{color:#888}
.row{display:flex;gap:.5rem;flex-wrap:wrap;align-items:center;margin:.8rem 0}
code{background:#f4f4f4;padding:.1rem .35rem;border-radius:4px}
small{color:#888}
</style></head><body>
<h1>HashVPN 兑换码管理</h1>
<div id="login" class="row">
  <input id="key" type="password" placeholder="管理密钥" style="width:220px">
  <button onclick="saveKey()">登录</button><span id="loginMsg" class="mut"></span>
</div>
<div id="app" style="display:none">
  <div class="row">
    <input id="count" type="number" value="1" min="1" max="500" style="width:70px"> 个
    <input id="days" type="number" step="0.01" placeholder="天数(空=永久)" style="width:130px">
    <label><input id="unlim" type="checkbox"> 永久</label>
    <input id="maxuses" type="number" min="1" placeholder="次数上限(空=不限)" style="width:140px">
    <input id="prefix" value="HV" style="width:60px">
    <input id="note" placeholder="备注(可选)" style="width:160px">
    <button onclick="create()">生成兑换码</button>
  </div>
  <div id="newCodes"></div>
  <table><thead><tr>
    <th>兑换码</th><th>时长</th><th>次数</th><th>状态</th><th>最近到期</th><th>备注</th><th></th>
  </tr></thead><tbody id="tb"></tbody></table>
</div>
<script>
let KEY = localStorage.getItem('hk') || '';
const $ = id => document.getElementById(id);
function headers(){ return {'content-type':'application/json','authorization':'Bearer '+KEY}; }
async function api(path, opt){
  const sep = path.includes('?') ? '&' : '?';
  const r = await fetch(path + sep + '_t=' + Date.now(), opt);
  if(r.status===401){ $('app').style.display='none'; $('login').style.display='flex'; throw new Error('unauthorized'); }
  return r.json();
}
function saveKey(){ KEY=$('key').value.trim(); localStorage.setItem('hk',KEY); load(); }
function fmtDur(s){ if(s==null) return '永久'; if(s%86400===0) return (s/86400)+'天'; if(s%3600===0) return (s/3600)+'小时'; return (s/60)+'分钟'; }
function fmtTs(ms){ return ms? new Date(ms).toLocaleString() : '-'; }
function statusOf(c){
  if(c.disabled) return '<span class="bad">已禁用</span>';
  if(c.uses===0) return '<span class="ok">未使用</span>';
  const live = c.licenses.filter(l=>!l.revoked && (!l.expires_at || l.expires_at>Date.now()));
  if(live.length===0) return '<span class="mut">已用完/过期</span>';
  return '<span class="ok">使用中 '+live.length+'/'+c.uses+'</span>';
}
async function load(){
  try{
    const d = await api('/api/admin/codes', {headers: headers()});
    $('login').style.display='none'; $('app').style.display='block';
    const tb = $('tb'); tb.innerHTML='';
    for(const c of d.codes){
      const exps = c.licenses.map(l=>l.expires_at).filter(x=>x);
      const nextExp = exps.length? Math.min(...exps) : null;
      const tr = document.createElement('tr');
      tr.innerHTML = '<td><code>'+c.code+'</code><br><small>'+c.licenses.map(l=>l.device||'?').join(', ')+'</small></td>'
        + '<td>'+fmtDur(c.duration_sec)+'</td>'
        + '<td>'+(c.max_uses==null?'不限':c.max_uses)+' <small>('+c.uses+')</small></td>'
        + '<td>'+statusOf(c)+'</td>'
        + '<td>'+fmtTs(nextExp)+'</td>'
        + '<td>'+(c.note||'')+'</td>';
      const td = document.createElement('td');
      const mk = (label, fn) => { const b=document.createElement('button'); b.textContent=label; b.onclick=fn; td.append(b,' '); };
      mk('改时长', ()=>editDur(c));
      mk('改次数', ()=>editUses(c));
      mk(c.disabled?'启用':'吊销', ()=>act(c.code, c.disabled?'enable':'revoke'));
      mk('删除', ()=>del(c.code));
      tr.appendChild(td); tb.appendChild(tr);
    }
  }catch(e){ $('loginMsg').textContent = e.message==='unauthorized'?'密钥错误':'加载失败'; }
}
async function editDur(c){
  const v = prompt('新时长（天数，小数可；留空=永久；取消=不改）\\n当前：'+fmtDur(c.duration_sec), '');
  if(v===null) return;
  await api('/api/admin/codes/'+c.code+'/config', {method:'POST', headers:headers(),
    body: JSON.stringify({duration_days: v===''?null:parseFloat(v)})});
  load();
}
async function editUses(c){
  const v = prompt('最大使用次数（留空=不限；取消=不改）\\n当前：'+(c.max_uses==null?'不限':c.max_uses), '');
  if(v===null) return;
  await api('/api/admin/codes/'+c.code+'/config', {method:'POST', headers:headers(),
    body: JSON.stringify({max_uses: v===''?null:parseInt(v)})});
  load();
}
async function act(code, action){
  await api('/api/admin/codes/'+code+'/'+action, {method:'POST', headers:headers()}); load();
}
async function del(code){
  if(!confirm('删除兑换码 '+code+'？所有已兑换授权也会失效。')) return;
  try{
    const r = await api('/api/admin/codes/'+code, {method:'DELETE', headers:headers()});
    if(!r.ok){ alert('删除失败：'+(r.error||'unknown')); return; }
  }catch(e){ alert('删除失败：'+e.message); return; }
  load();
}
async function create(){
  const days = $('unlim').checked ? null : ($('days').value===''?null:parseFloat($('days').value));
  const mu = $('maxuses').value===''?null:parseInt($('maxuses').value);
  const d = await api('/api/admin/codes', {method:'POST', headers:headers(),
    body: JSON.stringify({count:parseInt($('count').value)||1, duration_days:days, max_uses:mu, prefix:$('prefix').value||'HV', note:$('note').value})});
  $('newCodes').innerHTML = '<div class="row"><b>新生成：</b> '+ d.codes.map(c=>'<code>'+c+'</code>').join(' ') +'</div>';
  load();
}
if(KEY) load();
</script></body></html>`;

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const path = url.pathname;
    try {
      if (path === '/api/health') return json({ ok: true, ts: Date.now() });
      if (path === '/api/redeem' && request.method === 'POST') return await redeem(request, env);
      if (path === '/api/check' && request.method === 'POST') return await check(request, env);
      // Public update endpoints — same data GitHub Pages used to serve.
      const dl = path.match(new RegExp('^/dl/' + FILE_TYPE_RE + '$'));
      if (dl && (request.method === 'GET' || request.method === 'HEAD')) {
        return await serveFile(request, env, dl[1]);
      }
      if ((request.method === 'GET' || request.method === 'HEAD') && path === '/version.json') {
        const v = await env.CODES.get('version');
        if (!v) return json({ ok: false, error: 'not_found' }, 404);
        return new Response(request.method === 'HEAD' ? null : v, {
          headers: {
            'content-type': 'application/json; charset=utf-8',
            'cache-control': 'no-cache',
          },
        });
      }
      if (path.startsWith('/api/admin/')) return await admin(request, env, path);
      if ((request.method === 'GET' || request.method === 'HEAD') &&
          (path === '/' || path === '/admin' || path === '/index.html')) {
        return new Response(ADMIN_HTML, {
          headers: { 'content-type': 'text/html; charset=utf-8' },
        });
      }
      return new Response('not found', { status: 404 });
    } catch (e) {
      return json({ ok: false, error: 'internal' }, 500);
    }
  },
};
