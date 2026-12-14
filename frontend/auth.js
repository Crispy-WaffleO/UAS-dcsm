// ================= SHARED CONFIG & HELPERS =================
// dipakai di semua halaman (login, register, home, cart, history)

const USER_API = '/api/user';
const PRODUCT_API = '/api/product';
const CART_API = '/api/cart';
const ORDER_API = '/api/order';

const state = {
  token: localStorage.getItem('token') || null,
  user: JSON.parse(localStorage.getItem('user') || 'null'),
};

async function api(base, path, options = {}) {
  const headers = { 'Content-Type': 'application/json', ...(options.headers || {}) };
  if (state.token) headers.Authorization = `Bearer ${state.token}`;
  const res = await fetch(base + path, { ...options, headers });
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(data.error || `HTTP ${res.status}`);
  return data;
}

function currentUserId() {
  return state.user?.id || null;
}

function money(n) {
  return 'Rp' + Number(n).toLocaleString('id-ID');
}

// Panggil ini di halaman yang WAJIB login (home/cart/history).
// Kalau belum ada token, langsung tendang ke halaman login.
function requireLogin() {
  if (!state.token || !state.user) {
    window.location.href = 'index.html';
  }
}

// Panggil ini di halaman login/register.
// Kalau sudah login, tidak perlu lihat form login lagi -> langsung ke home.
function redirectIfLoggedIn() {
  if (state.token && state.user) {
    window.location.href = 'home.html';
  }
}

function doLogout() {
  // 1. Hapus token lokal
  localStorage.removeItem('token');
  localStorage.removeItem('user');
  // 2. Redirect ke Authentik logout untuk revoke session di sisi Authentik
  //    URL ini dibuat dari AUTH_ISSUER dan APP_SLUG di k3s/secrets/authentik-oidc.template.yaml
  //    dan FRONTEND_URL. Fallback ke URL standar jika env belum di-set.
  const authentikBase = (typeof AUTH_ISSUER !== 'undefined' && AUTH_ISSUER) ? AUTH_ISSUER.replace('https://', 'http://') : 'http://10.168.153.109:9000';
  const appSlug = 'ecomm-app';
  const frontendUrl = (typeof FRONTEND_URL !== 'undefined' && FRONTEND_URL) ? FRONTEND_URL : 'http://192.168.74.167';
  const nextUrl = encodeURIComponent(frontendUrl + '/index.html');
  const logoutUrl = `${authentikBase}/application/${appSlug}/logout/?next=${nextUrl}`;
  window.location.href = logoutUrl;
}

// Isi label session + tombol logout di topbar (dipanggil di halaman ber-nav)
function renderSessionLabel() {
  const label = document.getElementById('sessionLabel');
  if (label && state.user) label.textContent = `login sebagai ${state.user.name}`;
  const logoutBtn = document.getElementById('logoutBtn');
  if (logoutBtn) logoutBtn.addEventListener('click', doLogout);
}

// OIDC via Authentik: tangkap #token=... dari redirect /auth/callback,
// simpan ke localStorage supaya requireLogin() lolos.
async function consumeOidcToken() {
  const m = (location.hash || '').match(/[#&]token=([^&]+)/);
  if (!m) return false;
  const token = m[1];
  localStorage.setItem('token', token);
  state.token = token;
  history.replaceState(null, '', location.pathname + location.search);
  try {
    const user = await api(USER_API, '/users/me');
    // /users/me mengembalikan is_admin (snake_case) -> normalisasi ke isAdmin
    if (user.isAdmin === undefined && user.is_admin !== undefined) user.isAdmin = user.is_admin;
    localStorage.setItem('user', JSON.stringify(user));
    state.user = user;
    return true;
  } catch (err) {
    localStorage.removeItem('token');
    state.token = null;
    return false;
  }
}