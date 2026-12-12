// HashVPN license worker: redemption codes + admin page, KV-backed.
//
// KV layout:
//   code:{CODE}   -> { duration_sec|null, note, created_at, used }
//   lic:{CODE}    -> { license_id, device, used_at, expires_at|null, revoked }
//   licid:{UUID}  -> CODE

const CODE_CHARSET = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';

function json(data, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: {
      'content-type': 'application/json; charset=utf-8',
      'access-control-allow-origin': '*',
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

async function redeem(request, env) {
  let body;
  try { body = await request.json(); } catch { return json({ ok: false, error: 'bad_request' }, 400); }
  const code = norm(body.code);
  if (!code) return json({ ok: false, error: 'invalid_code' });

  const rec = await readJson(env.CODES, 'code:' + code);
  if (!rec) return json({ ok: false, error: 'invalid_code' });
  if (rec.disabled) return json({ ok: false, error: 'disabled' });

  const licKey = 'lic:' + code;
  let lic = await readJson(env.CODES, licKey);
  const now = Date.now();

  if (!lic) {
    lic = {
      license_id: crypto.randomUUID(),
      device: String(body.device || '').slice(0, 128),
      used_at: now,
      // duration_sec null = unlimited; otherwise expires duration after redeem.
      expires_at: rec.duration_sec == null ? null : now + rec.duration_sec * 1000,
      revoked: false,
    };
    await env.CODES.put(licKey, JSON.stringify(lic));
    await env.CODES.put('licid:' + lic.license_id, code);
    rec.used = true;
    await env.CODES.put('code:' + code, JSON.stringify(rec));
  }

  if (lic.revoked) return json({ ok: false, error: 'revoked' });
  return json({
    ok: true,
    license_id: lic.license_id,
    expires_at: lic.expires_at,
    duration_sec: rec.duration_sec ?? null,
  });
}

async function check(request, env) {
  let body;
  try { body = await request.json(); } catch { return json({ ok: false, error: 'bad_request' }, 400); }
  const licId = String(body.license_id || '');
  if (!licId) return json({ ok: false, error: 'bad_request' }, 400);

  const code = await env.CODES.get('licid:' + licId);
  if (!code) return json({ ok: true, active: false, expires_at: null });
  const lic = await readJson(env.CODES, 'lic:' + code);
  if (!lic) return json({ ok: true, active: false, expires_at: null });

  const now = Date.now();
  const active = !lic.revoked && (lic.expires_at == null || lic.expires_at > now);
  return json({ ok: true, active, expires_at: lic.expires_at, revoked: lic.revoked });
}

function authorized(request, env) {
  const h = request.headers.get('authorization') || '';
  return env.ADMIN_KEY && h === 'Bearer ' + env.ADMIN_KEY;
}

async function admin(request, env, path) {
  if (!authorized(request, env)) return json({ ok: false, error: 'unauthorized' }, 401);

  // GET /api/admin/codes
  if (path === '/api/admin/codes' && request.method === 'GET') {
    const out = [];
    let cursor;
    do {
      const list = await env.CODES.list({ prefix: 'code:', cursor });
      for (const k of list.keys) {
        const code = k.name.slice(5);
        const rec = await readJson(env.CODES, 'code:' + code);
        const lic = await readJson(env.CODES, 'lic:' + code);
        out.push({
          code,
          duration_sec: rec?.duration_sec ?? null,
          note: rec?.note || '',
          created_at: rec?.created_at || 0,
          used: !!rec?.used,
          disabled: !!rec?.disabled,
          license: lic ? {
            expires_at: lic.expires_at,
            revoked: lic.revoked,
            device: lic.device,
            used_at: lic.used_at,
          } : null,
        });
      }
      cursor = list.list_complete ? undefined : list.cursor;
    } while (cursor);
    out.sort((a, b) => b.created_at - a.created_at);
    return json({ ok: true, codes: out });
  }

  // POST /api/admin/codes {count, duration_days|null, prefix?, note?}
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
    const prefix = norm(body.prefix) || 'HV';
    const note = String(body.note || '').slice(0, 200);
    const codes = [];
    const now = Date.now();
    for (let i = 0; i < count; i++) {
      const code = genCode(prefix);
      await env.CODES.put('code:' + code, JSON.stringify({
        duration_sec: durationSec, note, created_at: now, used: false,
      }));
      codes.push(code);
    }
    return json({ ok: true, codes });
  }

  // DELETE /api/admin/codes/{code} or POST .../revoke
  const m = path.match(/^\/api\/admin\/codes\/([A-Z0-9-]+)(\/(revoke|enable))?$/);
  if (m) {
    const code = m[1];
    const action = m[3];
    const codeKey = 'code:' + code;
    const rec = await readJson(env.CODES, codeKey);
    if (!rec) return json({ ok: false, error: 'not_found' }, 404);

    if (request.method === 'DELETE' && !action) {
      const lic = await readJson(env.CODES, 'lic:' + code);
      await env.CODES.delete(codeKey);
      await env.CODES.delete('lic:' + code);
      if (lic?.license_id) await env.CODES.delete('licid:' + lic.license_id);
      return json({ ok: true });
    }
    if (request.method === 'POST' && action === 'revoke') {
      const lic = await readJson(env.CODES, 'lic:' + code);
      if (lic) {
        lic.revoked = true;
        await env.CODES.put('lic:' + code, JSON.stringify(lic));
      } else {
        rec.disabled = true;
        await env.CODES.put(codeKey, JSON.stringify(rec));
      }
      return json({ ok: true });
    }
    if (request.method === 'POST' && action === 'enable') {
      rec.disabled = false;
      await env.CODES.put(codeKey, JSON.stringify(rec));
      const lic = await readJson(env.CODES, 'lic:' + code);
      if (lic) {
        lic.revoked = false;
        await env.CODES.put('lic:' + code, JSON.stringify(lic));
      }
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
body{font-family:system-ui,sans-serif;max-width:960px;margin:2rem auto;padding:0 1rem;color:#222}
h1{font-size:1.4rem}table{width:100%;border-collapse:collapse;font-size:.9rem}
td,th{border-bottom:1px solid #ddd;padding:.4rem .5rem;text-align:left}
input,select,button{padding:.4rem .6rem;margin:.15rem;font-size:.9rem}
button{cursor:pointer}.ok{color:#16a34a}.bad{color:#dc2626}.mut{color:#888}
.row{display:flex;gap:.5rem;flex-wrap:wrap;align-items:center;margin:.8rem 0}
code{background:#f4f4f4;padding:.1rem .35rem;border-radius:4px}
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
    <input id="prefix" value="HV" style="width:60px">
    <input id="note" placeholder="备注(可选)" style="width:160px">
    <button onclick="create()">生成兑换码</button>
  </div>
  <div id="newCodes"></div>
  <table><thead><tr>
    <th>兑换码</th><th>时长</th><th>状态</th><th>到期时间</th><th>备注</th><th></th>
  </tr></thead><tbody id="tb"></tbody></table>
</div>
<script>
let KEY = localStorage.getItem('hk') || '';
const $ = id => document.getElementById(id);
function headers(){ return {'content-type':'application/json','authorization':'Bearer '+KEY}; }
async function api(path, opt){
  const r = await fetch(path, opt);
  if(r.status===401){ $('app').style.display='none'; $('login').style.display='flex'; throw new Error('unauthorized'); }
  return r.json();
}
function saveKey(){ KEY=$('key').value.trim(); localStorage.setItem('hk',KEY); load(); }
function fmtDur(s){ if(s==null) return '永久'; if(s%86400===0) return (s/86400)+'天'; if(s%3600===0) return (s/3600)+'小时'; return (s/60)+'分钟'; }
function fmtTs(ms){ return ms? new Date(ms).toLocaleString() : '-'; }
async function load(){
  try{
    const d = await api('/api/admin/codes', {headers: headers()});
    $('login').style.display='none'; $('app').style.display='block';
    const tb = $('tb'); tb.innerHTML='';
    for(const c of d.codes){
      const tr = document.createElement('tr');
      const lic = c.license;
      const status = lic ? (lic.revoked?'<span class="bad">已吊销</span>':(lic.expires_at&&lic.expires_at<Date.now()?'<span class="bad">已过期</span>':'<span class="ok">使用中</span>'))
                         : (c.used?'<span class="mut">已兑换</span>':(c.disabled?'<span class="bad">已禁用</span>':'<span class="ok">未使用</span>'));
      tr.innerHTML = '<td><code>'+c.code+'</code></td><td>'+fmtDur(c.duration_sec)+'</td><td>'+status+'</td><td>'+fmtTs(lic&&lic.expires_at)+'</td><td>'+ (c.note||'') +'</td>';
      const td = document.createElement('td');
      const b1 = document.createElement('button');
      b1.textContent = lic&&lic.revoked ? '恢复' : '吊销';
      b1.onclick = () => act(c.code, lic&&lic.revoked?'enable':'revoke');
      const b2 = document.createElement('button'); b2.textContent='删除'; b2.onclick=()=>del(c.code);
      td.append(b1,' ',b2); tr.appendChild(td); tb.appendChild(tr);
    }
  }catch(e){ $('loginMsg').textContent = e.message==='unauthorized'?'密钥错误':'加载失败'; }
}
async function act(code, action){
  await api('/api/admin/codes/'+code+'/'+action, {method:'POST', headers:headers()}); load();
}
async function del(code){
  if(!confirm('删除兑换码 '+code+'？已兑换的授权也会失效。')) return;
  await api('/api/admin/codes/'+code, {method:'DELETE', headers:headers()}); load();
}
async function create(){
  const days = $('unlim').checked ? null : ($('days').value===''?null:parseFloat($('days').value));
  const d = await api('/api/admin/codes', {method:'POST', headers:headers(),
    body: JSON.stringify({count:parseInt($('count').value)||1, duration_days:days, prefix:$('prefix').value||'HV', note:$('note').value})});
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
