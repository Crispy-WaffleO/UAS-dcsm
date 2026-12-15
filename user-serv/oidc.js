'use strict';
/**
 * OIDC login via Authentik (https://goauthentik.io) untuk user-serv.
 *
 * Menyediakan dua endpoint (dipasang di server.js):
 *   GET /auth/login    -> redirect browser ke halaman login Authentik
 *                        (password + MFA/TOTP terjadi di sana).
 *   GET /auth/callback -> Authentik redirect ke sini dengan ?code=...
 *                        tukar code jadi token, find-or-create user by email,
 *                        terbitkan JWT app, redirect ke frontend.
 *
 * Konfigurasi 100% dari environment (lihat k3s/secrets/authentik-oidc.template.yaml):
 *   AUTH_ISSUER        mis. http://10.168.153.109:9000/application/o/ecomm-app/
 *   AUTH_CLIENT_ID     mis. ecomm-app
 *   AUTH_CLIENT_SECRET dari Secret `authentik-oidc` (JANGAN plaintext)
 *   AUTH_REDIRECT_URI  WAJIB sama persis dengan Redirect URI di Authentik,
 *                      mis. http://192.168.74.167/api/user/auth/callback
 *                      (lewat ingress; middleware strip prefix /api/user).
 *   AUTH_SCOPE         default 'openid profile email groups'
 *   AUTH_ADMIN_GROUP   default 'app-admin'
 *   FRONTEND_URL       default 'http://192.168.74.167'
 *
 * Kalau AUTH_* belum di-set, kedua endpoint menjawab 503 dan login lokal
 * tetap jalan normal (graceful degradation).
 *
 * RBAC: is_admin disinkron dari claim `groups` Authentik SETIAP login OIDC.
 * Authentik adalah sumber kebenaran untuk admin; user register biasa tetap
 * is_admin=false kecuali diubah manual di DB.
 */
const crypto = require('crypto');
const bcrypt = require('bcryptjs');

const ISSUER = process.env.AUTH_ISSUER || '';
const CLIENT_ID = process.env.AUTH_CLIENT_ID || '';
const CLIENT_SECRET = process.env.AUTH_CLIENT_SECRET || '';
const REDIRECT_URI = process.env.AUTH_REDIRECT_URI || '';
const SCOPE = process.env.AUTH_SCOPE || 'openid profile email groups';
const ADMIN_GROUP = process.env.AUTH_ADMIN_GROUP || 'app-admin';
// >>> PINDAH-JARINGAN: default di bawah hanya fallback; nilai asli dari env FRONTEND_URL
const FRONTEND_URL = (process.env.FRONTEND_URL || 'http://192.168.74.167').replace(/\/+$/, '');

function isConfigured() {
  return Boolean(ISSUER && CLIENT_ID && REDIRECT_URI);
}

let openidClientLib = null;
function oidcLib() {
  if (!openidClientLib) openidClientLib = require('openid-client');
  return openidClientLib;
}

let clientPromise = null;
async function getClient() {
  if (!isConfigured()) {
    const err = new Error('oidc_not_configured');
    err.status = 503;
    throw err;
  }
  if (!clientPromise) {
    const { Issuer } = oidcLib();
    clientPromise = Issuer.discover(ISSUER).then((issuer) => new issuer.Client({
      client_id: CLIENT_ID,
      client_secret: CLIENT_SECRET,
      redirect_uris: [REDIRECT_URI],
      response_types: ['code'],
    }));
    clientPromise.catch(() => { clientPromise = null; });
  }
  return clientPromise;
}

function parseCookies(req) {
  const out = {};
  const header = req.headers.cookie || '';
  header.split(';').forEach((part) => {
    const idx = part.indexOf('=');
    if (idx > 0) out[part.slice(0, idx).trim()] = decodeURIComponent(part.slice(idx + 1).trim());
  });
  return out;
}

function cookieFlags() {
  const secure = process.env.COOKIE_SECURE === 'true';
  return 'HttpOnly; Path=/; Max-Age=600; SameSite=Lax' + (secure ? '; Secure' : '');
}

function setStateCookies(res, state, nonce) {
  const flags = cookieFlags();
  res.setHeader('Set-Cookie', [
    'oidc_state=' + state + '; ' + flags,
    'oidc_nonce=' + nonce + '; ' + flags,
  ]);
}

function clearStateCookies(res) {
  res.setHeader('Set-Cookie', [
    'oidc_state=; HttpOnly; Path=/; Max-Age=0; SameSite=Lax',
    'oidc_nonce=; HttpOnly; Path=/; Max-Age=0; SameSite=Lax',
  ]);
}

async function loginRedirect(req, res) {
  try {
    const { generators } = oidcLib();
    const client = await getClient();
    const state = generators.state();
    const nonce = generators.nonce();
    setStateCookies(res, state, nonce);
    const url = client.authorizationUrl({ scope: SCOPE, state, nonce });
    console.log('[oidc] redirect login -> ' + url.split('?')[0]);
    res.redirect(url);
  } catch (err) {
    if (res.headersSent) return;
    if (err.status === 503 || err.message === 'oidc_not_configured') {
      return res.status(503).json({ error: 'oidc_not_configured' });
    }
    console.error('[oidc] login error', err.message);
    return res.status(502).json({ error: 'oidc_unreachable', detail: err.message });
  }
}

async function handleCallback(req, res, deps) {
  try {
    oidcLib();
    const cookies = parseCookies(req);
    if (!cookies.oidc_state || cookies.oidc_state !== req.query.state) {
      clearStateCookies(res);
      return res.status(401).json({ error: 'invalid_state' });
    }
    const client = await getClient();
    const params = client.callbackParams(req);
    const tokenSet = await client.callback(REDIRECT_URI, params, {
      state: cookies.oidc_state,
      nonce: cookies.oidc_nonce,
    });
    clearStateCookies(res);
    const userinfo = await client.userinfo(tokenSet);
    const email = (userinfo.email || '').toLowerCase();
    if (!email) return res.status(401).json({ error: 'oidc_no_email' });
    const groups = Array.isArray(userinfo.groups) ? userinfo.groups : [];
    const isAdmin = Array.isArray(groups) &&
  groups.some((g) => (typeof g === 'string' ? g : g && g.name) === ADMIN_GROUP);
    const name = userinfo.name || userinfo.preferred_username || email.split('@')[0];

    const found = await deps.pool.query('SELECT * FROM users WHERE email = $1', [email]);
    let user = found.rows[0];
    if (!user) {
      const randomPw = crypto.randomBytes(32).toString('hex');
      const hash = await bcrypt.hash(randomPw, 10);
      const created = await deps.pool.query(
        'INSERT INTO users (name, email, password_hash, is_admin) VALUES ($1,$2,$3,$4) RETURNING id, name, email, is_admin, created_at',
        [name, email, hash, isAdmin]
      );
      user = created.rows[0];
      await deps.pool.query('INSERT INTO user_order_summary (user_id) VALUES ($1) ON CONFLICT DO NOTHING', [user.id]);
      await deps.publish('user.created', user);
      console.log('[oidc] user baru dari Authentik: ' + email + ' admin=' + isAdmin);
    } else if (user.is_admin !== isAdmin) {
      const updated = await deps.pool.query(
        'UPDATE users SET is_admin = $1 WHERE id = $2 RETURNING id, name, email, is_admin, created_at',
        [isAdmin, user.id]
      );
      user = updated.rows[0];
      console.log('[oidc] sinkron is_admin ' + email + ' -> ' + isAdmin);
    }
    const token = deps.signToken(user);
    return res.redirect(FRONTEND_URL + '/home.html#token=' + token);
  } catch (err) {
    if (res.headersSent) return;
    if (err.status === 503 || err.message === 'oidc_not_configured') {
      return res.status(503).json({ error: 'oidc_not_configured' });
    }
    console.error('[oidc] callback error', err.message);
    return res.status(502).json({ error: 'oidc_callback_failed', detail: err.message });
  }
}

module.exports = { isConfigured, loginRedirect, handleCallback };
