/**
 * FocusIn License Key 簽發 Worker（Cloudflare Workers）
 *
 * 私鑰只存在本 Worker 的 Secret 中，絕不進前端 / 靜態站。
 *
 * 環境變數（Secret）：
 *   LICENSE_SEED         Ed25519 私鑰 seed，raw 32 bytes 的 base64（與 tools/license-keys 相同金鑰對）
 *   ADMIN_KEY            管理員密碼（官網「發 key」區塊用 header x-admin-key 傳入）
 *   LICENSE_PUB          公鑰 raw 32B base64（可選；未設定時自動由 LICENSE_SEED 推導或使用預設公鑰）
 *   DODO_WEBHOOK_SECRET  Dodo Payments Webhook HMAC-SHA256 驗證密鑰（必填以啟用 /dodo-webhook）
 *
 * API：
 *   POST /api/license/gen           body {email, months}  header x-admin-key → {key, expiry, email}
 *   GET  /api/license/verify?key=... → {valid, status, expiry}
 *   GET  /api/license/pub           → {pubKeyB64}（供前端 verify 用，公鑰可公開）
 *   GET  /api/license/list          header x-admin-key → 簽發記錄後台（email / key / expiry / 狀態）
 */
import { createHmac, createPrivateKey, createPublicKey, sign, timingSafeEqual, verify } from 'node:crypto';

const PKCS8_PREFIX = Buffer.from('302e020100300506032b657004220420', 'hex');
const SPKI_PREFIX = Buffer.from('302a300506032b6570032100', 'hex');
const DEFAULT_PUB_B64 = 'dQt5nXA1NJQt2rkNoTdycK5SjTn+ZBkIZm5qjaoRxLA=';

function b64url(buf) { return Buffer.from(buf).toString('base64url'); }
function fromB64url(s) {
  let b = String(s || '').replace(/-/g, '+').replace(/_/g, '/');
  while (b.length % 4) b += '=';
  return Buffer.from(b, 'base64');
}

function safeEqualStr(a, b) {
  if (typeof a !== 'string' || typeof b !== 'string') return false;
  const bufA = Buffer.from(a, 'utf8');
  const bufB = Buffer.from(b, 'utf8');
  if (bufA.length !== bufB.length || bufA.length === 0) return false;
  return timingSafeEqual(bufA, bufB);
}

function isAuthorizedAdmin(request, env) {
  const admin = request.headers.get('x-admin-key') || '';
  return Boolean(env.ADMIN_KEY) && safeEqualStr(admin, String(env.ADMIN_KEY));
}

/** 到期日：N 個月後的 1 號（每月 1 號繳費制，UTC 日期一致） */
function expiryAfterMonths(months) {
  const d = new Date();
  d.setUTCDate(1);
  d.setUTCMonth(d.getUTCMonth() + months);
  return d.getUTCFullYear() + '-' + String(d.getUTCMonth() + 1).padStart(2, '0') + '-01';
}

function privateKeyFromSeed(env) {
  if (!env.LICENSE_SEED) throw new Error('LICENSE_SEED 未設定');
  const seed = fromB64url(env.LICENSE_SEED);
  if (seed.length !== 32) throw new Error('LICENSE_SEED 必須是 32 bytes base64');
  const der = Buffer.concat([PKCS8_PREFIX, seed]);
  return createPrivateKey({ key: der, format: 'der', type: 'pkcs8' });
}

function resolvePublicKeyRawB64(env) {
  if (env.LICENSE_PUB) return String(env.LICENSE_PUB).trim();
  if (env.LICENSE_SEED) {
    try {
      const priv = privateKeyFromSeed(env);
      const spki = createPublicKey(priv).export({ format: 'der', type: 'spki' });
      return Buffer.from(spki).subarray(spki.length - 32).toString('base64');
    } catch {}
  }
  return DEFAULT_PUB_B64;
}

function corsHeaders(request, env) {
  const origin = request.headers.get('Origin') || '';
  const configured = String(env.ALLOWED_ORIGINS || 'https://focusin.pages.dev')
    .split(',').map((s) => s.trim()).filter(Boolean);
  const isLocal = /^http:\/\/(localhost|127\.0\.0\.1)(:\d+)?$/.test(origin);
  const allowOrigin = origin && (configured.includes(origin) || isLocal) ? origin : configured[0];
  return {
    'Access-Control-Allow-Origin': allowOrigin,
    'Vary': 'Origin',
    'Access-Control-Allow-Methods': 'POST, GET, OPTIONS',
    'Access-Control-Allow-Headers': 'Content-Type, x-admin-key',
  };
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const path = url.pathname;

    // CORS：只允許官網來源（可用 ALLOWED_ORIGINS 環境變數覆寫，逗號分隔）。
    // 不再使用 '*'，避免任何第三方網站都能直接呼叫管理端點。
    const cors = corsHeaders(request, env);
    if (request.method === 'OPTIONS') {
      return new Response(null, { status: 204, headers: cors });
    }

    try {
      if (request.method === 'POST' && path === '/api/license/gen') {
        return await genKey(request, env, cors);
      }
      if (request.method === 'GET' && path === '/api/license/verify') {
        return await verifyKey(url, env, cors);
      }
      if (request.method === 'GET' && path === '/api/license/pub') {
        return json({ pubKeyB64: resolvePublicKeyRawB64(env) }, cors);
      }
      if (request.method === 'GET' && path === '/api/license/list') {
        return await listKeys(request, env, cors);
      }
      // 簽發 + 直接寄送到客戶信箱（付款成功後由後台觸發）
      if (request.method === 'POST' && path === '/api/license/email') {
        return await genAndEmail(request, env, cors);
      }
      // Dodo Payments Webhook（付款成功 → 自動簽發 + 寄信）
      if (request.method === 'POST' && path === '/api/license/dodo-webhook') {
        return await dodoWebhook(request, env, cors);
      }
      return json({ error: 'not found' }, { ...cors }, 404);
    } catch (e) {
      return json({ error: 'server error', detail: String(e && e.message || e) }, { ...cors }, 500);
    }
  },
};

async function genKey(request, env, cors) {
  if (!isAuthorizedAdmin(request, env)) {
    return json({ error: 'forbidden' }, { ...cors }, 403);
  }
  let body;
  try { body = await request.json(); } catch { body = {}; }
  const email = String(body.email || '').trim().toLowerCase();
  const months = parseInt(body.months, 10);
  if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) {
    return json({ error: 'invalid email' }, { ...cors }, 400);
  }
  if (!(months >= 1 && months <= 36)) {
    return json({ error: 'months 必須在 1~36' }, { ...cors }, 400);
  }
  const expiry = expiryAfterMonths(months);
  const payload = JSON.stringify({ e: email, p: 'pro', x: expiry });
  const priv = privateKeyFromSeed(env);
  const sig = sign(null, Buffer.from(payload), priv);
  const key = `FI-PRO-${b64url(payload)}.${b64url(sig)}`;
  // 存入 KV（後台列表）：k:<email> → 最新一條記錄
  try {
    if (env.LICENSE_KV) {
      const record = { email, key, expiry, issuedAt: new Date().toISOString() };
      await env.LICENSE_KV.put(`k:${email}`, JSON.stringify(record));
    }
  } catch (e) {
    // KV 寫入失敗不阻斷簽發，但回傳標記供診斷
    return json({ key, expiry, email, kvWarning: String(e && e.message || e) }, cors);
  }
  return json({ key, expiry, email }, cors);
}

async function listKeys(request, env, cors) {
  if (!isAuthorizedAdmin(request, env)) {
    return json({ error: 'forbidden' }, { ...cors }, 403);
  }
  if (!env.LICENSE_KV) {
    return json({ count: 0, items: [] }, cors);
  }
  const today = new Date();
  today.setUTCHours(0, 0, 0, 0);
  const items = [];
  let cursor;
  do {
    const page = await env.LICENSE_KV.list({ prefix: 'k:', cursor });
    for (const k of page.keys) {
      try {
        const v = JSON.parse(await env.LICENSE_KV.get(k.name));
        if (!v || !v.key) continue;
        const expDate = new Date(v.expiry + 'T00:00:00Z');
        v.status = today >= expDate ? 'expired' : 'active';
        items.push(v);
      } catch {}
    }
    cursor = page.list_complete ? undefined : page.cursor;
  } while (cursor);
  // 依簽發時間新→舊排序
  items.sort((a, b) => (b.issuedAt || '').localeCompare(a.issuedAt || ''));
  return json({ count: items.length, items }, cors);
}

async function verifyKey(url, env, cors) {
  const key = (url.searchParams.get('key') || '').trim();
  if (!key) return json({ valid: false, status: 'invalid', reason: 'empty' }, cors);
  const parts = key.split('.');
  if (parts.length !== 2) return json({ valid: false, status: 'invalid', reason: 'format' }, cors);
  const p64 = parts[0].startsWith('FI-PRO-') ? parts[0].slice(7) : parts[0];
  try {
    const payload = fromB64url(p64);
    const sig = fromB64url(parts[1]);
    const pubRaw = fromB64url(resolvePublicKeyRawB64(env));
    if (pubRaw.length !== 32) {
      return json({ valid: false, status: 'invalid', reason: 'pubkey_config' }, cors);
    }
    const pub = createPublicKey({ key: Buffer.concat([SPKI_PREFIX, pubRaw]), format: 'der', type: 'spki' });
    const ok = verify(null, payload, pub, sig);
    if (!ok) return json({ valid: false, status: 'invalid', reason: 'signature' }, cors);
    const obj = JSON.parse(payload.toString('utf8'));
    const expiry = obj.x;
    if (obj.p !== 'pro' || typeof expiry !== 'string' || !/^\d{4}-\d{2}-01$/.test(expiry)) {
      return json({ valid: false, status: 'invalid', reason: 'payload' }, cors);
    }
    const today = new Date();
    today.setUTCHours(0, 0, 0, 0);
    const expDate = new Date(expiry + 'T00:00:00Z');
    const status = today >= expDate ? 'expired' : 'pro';
    return json({ valid: true, status, expiry, email: obj.e }, cors);
  } catch (e) {
    return json({ valid: false, status: 'invalid', reason: 'decode', detail: String(e && e.message || e) }, cors);
  }
}

function json(obj, headers, status = 200) {
  return new Response(JSON.stringify(obj), {
    status,
    headers: { 'Content-Type': 'application/json', ...headers },
  });
}

/* ===================== 簽發 + 寄送（付款後自動發 Key） ===================== */

// 共用：簽發 key + 存 KV（回傳 key 或拋錯）
async function issueKey(email, months, env) {
  const safeMonths = Math.min(36, Math.max(1, parseInt(months, 10) || 1));
  const expiry = expiryAfterMonths(safeMonths);
  const payload = JSON.stringify({ e: email, p: 'pro', x: expiry });
  const priv = privateKeyFromSeed(env);
  const sig = sign(null, Buffer.from(payload), priv);
  const key = `FI-PRO-${b64url(payload)}.${b64url(sig)}`;
  if (env.LICENSE_KV) {
    const record = { email, key, expiry, issuedAt: new Date().toISOString() };
    await env.LICENSE_KV.put(`k:${email}`, JSON.stringify(record));
  }
  return { key, expiry };
}

// 寄送郵件（Resend）。from 需在 Resend 驗證過網域。
async function sendLicenseEmail(to, key, expiry, env) {
  const apiKey = env.RESEND_API_KEY;
  if (!apiKey) throw new Error('RESEND_API_KEY 未設定');
  const from = env.MAIL_FROM || 'FocusIn <key@focusin.app>';
  const subject = `Your FocusIn Pro License Key (valid until ${expiry})`;
  const html = `<!doctype html><html><body style="margin:0;padding:0;background:#faf7f5;font-family:-apple-system,'PingFang HK','PingFang TC',sans-serif">
    <div style="max-width:560px;margin:24px auto;background:#ffffff;border-radius:16px;overflow:hidden;border:1px solid #f0e6e0">
      <div style="background:#fde8e1;padding:28px 32px;text-align:center">
        <div style="font-size:26px;font-weight:800;letter-spacing:-0.5px;color:#c2410c">FocusIn</div>
        <div style="color:#9a3412;font-size:13px;margin-top:2px">Screen sharing beyond AirPlay</div>
      </div>
      <div style="padding:32px">
        <h2 style="margin:0 0 8px;font-size:18px;color:#1f2937">Your Pro License Key is ready</h2>
        <p style="color:#6b7280;font-size:14px;margin:0 0 20px">Paste this key into <b>FocusIn → Audio &amp; Pro</b> to unlock Pro.</p>
        <div style="background:#f3f4f6;border:1px dashed #d1d5db;border-radius:10px;padding:16px 18px;font-family:Menlo,monospace;font-size:12px;word-break:break-all;color:#111827">${key}</div>
        <p style="font-size:13px;color:#6b7280;margin:16px 0 0">Valid until <b>${expiry}</b> (monthly billing, renews on the 1st).</p>
        <p style="font-size:13px;color:#6b7280;margin:20px 0 0">Questions? Contact <a href="https://www.instagram.com/marco.tsk_smile" style="color:#4f46e5">@marco.tsk_smile</a></p>
      </div>
    </div></body></html>`;
  const resp = await fetch('https://api.resend.com/emails', {
    method: 'POST',
    headers: {
      'Authorization': `Bearer ${apiKey}`,
      'Content-Type': 'application/json',
    },
    body: JSON.stringify({ from, to: [to], subject, html }),
  });
  const data = await resp.json().catch(() => ({}));
  if (!resp.ok) throw new Error(`Resend 寄送失敗 (${resp.status}): ${JSON.stringify(data)}`);
  return data;
}

// POST /api/license/email：admin 保護。body {email, months} → 簽發 + 寄信。
async function genAndEmail(request, env, cors) {
  if (!isAuthorizedAdmin(request, env)) {
    return json({ error: 'forbidden' }, { ...cors }, 403);
  }
  let body;
  try { body = await request.json(); } catch { body = {}; }
  const email = String(body.email || '').trim().toLowerCase();
  const months = parseInt(body.months, 10);
  if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) {
    return json({ error: 'invalid email' }, { ...cors }, 400);
  }
  if (!(months >= 1 && months <= 36)) {
    return json({ error: 'months 必須在 1~36' }, { ...cors }, 400);
  }
  const { key, expiry } = await issueKey(email, months, env);
  try {
    const mail = await sendLicenseEmail(email, key, expiry, env);
    return json({ ok: true, key, expiry, email, mailId: mail.id || null }, cors);
  } catch (e) {
    // Key 已簽發但寄信失敗：回傳 key 並標記 mailError，避免客戶拿不到 Key
    return json({ ok: true, key, expiry, email, mailError: String(e && e.message || e) }, cors);
  }
}

function verifyWebhookSignature(request, rawBody, secret) {
  // 1) Standard Webhooks 格式（webhook-id / webhook-timestamp / webhook-signature: v1,<base64>）
  const svixId = request.headers.get('webhook-id');
  const svixTs = request.headers.get('webhook-timestamp');
  const svixSig = request.headers.get('webhook-signature');
  if (svixId && svixTs && svixSig) {
    // 重放保護：時間戳必須在 ±5 分鐘內
    const tsNum = Number(svixTs);
    if (!Number.isFinite(tsNum) || Math.abs(Date.now() / 1000 - tsNum) > 300) return false;
    const secretBytes = secret.startsWith('whsec_')
      ? Buffer.from(secret.slice(6), 'base64')
      : Buffer.from(secret, 'utf8');
    const signedPayload = `${svixId}.${svixTs}.${rawBody}`;
    const expectedB64 = createHmac('sha256', secretBytes).update(signedPayload).digest('base64');
    const candidates = svixSig.split(/\s+/).map(s => s.trim());
    for (const item of candidates) {
      const val = item.startsWith('v1,') ? item.slice(3) : item;
      if (safeEqualStr(val, expectedB64)) return true;
    }
  }

  // 2) X-Dodo-Signature 格式（純 hex、v1=<hex>、或 t=<ts>,v1=<hex>）
  const dodoSig = request.headers.get('X-Dodo-Signature') || '';
  if (!dodoSig) return false;
  const tokens = dodoSig.split(',').map(s => s.trim()).filter(Boolean);
  let timestamp = null;
  let providedHex = null;
  for (const tok of tokens) {
    if (tok.startsWith('t=')) {
      timestamp = tok.slice(2);
    } else if (tok.startsWith('v1=')) {
      providedHex = tok.slice(3).toLowerCase();
    } else if (/^[0-9a-f]{64}$/i.test(tok)) {
      providedHex = tok.toLowerCase();
    }
  }
  if (!providedHex) return false;

  // 重放保護：若簽章帶時間戳（t=<unix秒>），必須在 ±5 分鐘內
  if (timestamp) {
    const tsNum = Number(timestamp);
    if (!Number.isFinite(tsNum) || Math.abs(Date.now() / 1000 - tsNum) > 300) return false;
  }

  const expectedRawHex = createHmac('sha256', secret).update(rawBody).digest('hex').toLowerCase();
  if (safeEqualStr(providedHex, expectedRawHex)) return true;

  if (timestamp) {
    const expectedTsHex = createHmac('sha256', secret).update(`${timestamp}.${rawBody}`).digest('hex').toLowerCase();
    if (safeEqualStr(providedHex, expectedTsHex)) return true;
  }
  return false;
}

// Dodo Payments Webhook（付款成功 → 自動簽發 + 寄信）。
// 強制驗證簽名，未配置 DODO_WEBHOOK_SECRET 時拒絕執行，防止未授權鑄造 License Key。
async function dodoWebhook(request, env, cors) {
  const secret = env.DODO_WEBHOOK_SECRET;
  if (!secret) {
    return json({ error: 'webhook secret not configured' }, { ...cors }, 503);
  }
  const raw = await request.text();
  if (!verifyWebhookSignature(request, raw, String(secret))) {
    return json({ error: 'invalid signature' }, { ...cors }, 401);
  }
  let body;
  try {
    body = JSON.parse(raw);
  } catch {
    return json({ error: 'invalid json' }, { ...cors }, 400);
  }

  // 付款成功 / 訂閱啟用事件（排除 failed / cancelled / refunded 等負向事件）
  const event = String(body.event || body.type || (body.data && body.data.type) || '');
  const statusStr = String((body.data && body.data.status) || body.status || '');
  const isNegative = /fail|cancel|expire|refund|dispute|past_due/i.test(event) ||
    /fail|cancel|expire|refund|dispute|past_due/i.test(statusStr);
  const isPaid = !isNegative && (
    /payment\.succeeded|subscription\.(active|renewed)|invoice\.paid|^paid$|^succeeded$|^active$/i.test(event) ||
    /^paid$|^succeeded$|^active$/i.test(statusStr)
  );
  if (!isPaid) {
    return json({ ok: true, ignored: event || 'no-payment-event' }, cors);
  }

  // 嘗試從多種欄位結構取 email / 月份
  const email = String(
    (body.customer && body.customer.email) ||
    (body.data && body.data.customer && body.data.customer.email) ||
    (body.subscription && body.subscription.customer && body.subscription.customer.email) ||
    (body.data && body.data.email) ||
    body.email || ''
  ).trim().toLowerCase();
  if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) {
    return json({ ok: false, error: 'no email in webhook payload' }, { ...cors }, 400);
  }
  const rawMonths = parseInt((body.data && body.data.months) || body.months, 10);
  const months = Number.isFinite(rawMonths) ? Math.min(36, Math.max(1, rawMonths)) : 1;
  const { key, expiry } = await issueKey(email, months, env);
  try {
    const mail = await sendLicenseEmail(email, key, expiry, env);
    return json({ ok: true, expiry, email, mailId: mail.id || null }, cors);
  } catch (e) {
    return json({ ok: false, expiry, email, mailError: String(e && e.message || e) }, { ...cors }, 502);
  }
}
