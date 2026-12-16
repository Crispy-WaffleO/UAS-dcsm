require('dotenv').config();
const express = require('express');
const cors = require('cors');
const bcrypt = require('bcryptjs');
const jwt = require('jsonwebtoken');
const { pool, initDb } = require('./db');
const { connectWithRetry, publish, subscribe } = require('./rabbitmq');
const oidc = require('./oidc');

const app = express();
app.use(cors());
app.use(express.json());

const PORT = process.env.PORT || 3000;
const JWT_SECRET = process.env.JWT_SECRET;
if (!JWT_SECRET) {
  throw new Error('JWT_SECRET wajib diatur melalui environment (tidak ada fallback)');
}
if (!process.env.DB_PASSWORD) {
  throw new Error('DB_PASSWORD wajib diatur melalui environment (tidak ada fallback)');
}
if (!process.env.DB_USER) {
  throw new Error('DB_USER wajib diatur melalui environment (tidak ada fallback)');
}

const os = require('os');

app.get('/health', (req, res) => res.json({
  status: 'ok',
  service: 'user-serv',
  hostname: process.env.HOSTNAME || os.hostname(),
}));

// ---------- Register ----------
app.post('/users/register', async (req, res) => {
  const { name, email, password } = req.body;
  if (!name || !email || !password) {
    return res.status(400).json({ error: 'name, email, password are required' });
  }
  try {
    const hash = await bcrypt.hash(password, 10);
    // is_admin SENGAJA tidak diambil dari req.body -- akun admin cuma bisa
    // dibuat lewat SQL manual, tidak pernah lewat endpoint register publik.
    const { rows } = await pool.query(
      `INSERT INTO users (name, email, password_hash, is_admin) VALUES ($1,$2,$3,false)
       RETURNING id, name, email, is_admin, created_at`,
      [name, email, hash]
    );
    const user = rows[0];
    await pool.query(
      `INSERT INTO user_order_summary (user_id) VALUES ($1) ON CONFLICT DO NOTHING`,
      [user.id]
    );
    await publish('user.created', user);
    res.status(201).json(user);
  } catch (err) {
    if (err.code === '23505') return res.status(409).json({ error: 'email_already_registered' });
    console.error(err);
    res.status(500).json({ error: 'internal_error' });
  }
});

// ---------- Login ----------
app.post('/users/login', async (req, res) => {
  const { email, password } = req.body;
  try {
    const { rows } = await pool.query('SELECT * FROM users WHERE email = $1', [email]);
    const user = rows[0];
    if (!user) return res.status(401).json({ error: 'invalid_credentials' });
    const ok = await bcrypt.compare(password, user.password_hash);
    if (!ok) return res.status(401).json({ error: 'invalid_credentials' });
    const token = jwt.sign(
      { sub: user.id, email: user.email, isAdmin: user.is_admin },
      JWT_SECRET,
      { expiresIn: '7d' }
    );
    res.json({ token, user: { id: user.id, name: user.name, email: user.email, isAdmin: user.is_admin } });
  } catch (err) {
    console.error(err);
    res.status(500).json({ error: 'internal_error' });
  }
});

// ---------- OIDC via Authentik (opsional; 503 bila AUTH_* belum di-set) ----------
app.get('/auth/login', (req, res) => {
  oidc.loginRedirect(req, res);
});

// ---------- OIDC Callback ----------
app.get('/auth/callback', (req, res) => {
  oidc.handleCallback(req, res, {
    pool,
    signToken: (user) => jwt.sign(
      { sub: user.id, email: user.email, isAdmin: user.is_admin },
      JWT_SECRET,
      { expiresIn: '7d' }
    ),
    publish,
  });
});

// ---------- Dapatkan user login saat ini (dari JWT) ----------
app.get('/users/me', async (req, res) => {
  const auth = req.headers.authorization || '';
  const m = auth.match(/^Bearer\s+(.+)$/i);
  if (!m) return res.status(401).json({ error: 'missing_token' });
  try {
    const payload = jwt.verify(m[1], JWT_SECRET);
    const { rows } = await pool.query(
      'SELECT id, name, email, is_admin, created_at FROM users WHERE id = $1',
      [payload.sub]
    );
    if (rows.length === 0) return res.status(404).json({ error: 'user_not_found' });
    const user = rows[0];
    res.json({
      id: user.id,
      name: user.name,
      email: user.email,
      is_admin: user.is_admin,
      isAdmin: user.is_admin,
    });
  } catch (err) {
    return res.status(401).json({ error: 'invalid_token' });
  }
});

// ---------- Event consumer: update ringkasan order ----------
async function handleOrderCreated(routingKey, payload) {
  await pool.query(
    `INSERT INTO user_order_summary (user_id, last_order_id, last_order_total, total_orders, updated_at)
     VALUES ($1, $2, $3, 1, now())
     ON CONFLICT (user_id) DO UPDATE SET
       last_order_id = EXCLUDED.last_order_id,
       last_order_total = EXCLUDED.last_order_total,
       total_orders = user_order_summary.total_orders + 1,
       updated_at = now()`,
    [payload.userId, payload.orderId, payload.total]
  );
  console.log(`[user-serv] ringkasan order user ${payload.userId} diperbarui`);
}

async function start() {
  await initDb();
  await connectWithRetry();
  await subscribe('user-serv', ['order.created'], handleOrderCreated);
  app.listen(PORT, () => console.log(`[user-serv] listening on :${PORT}`));
}

start().catch((err) => {
  console.error('[user-serv] failed to start', err);
  process.exit(1);
});
