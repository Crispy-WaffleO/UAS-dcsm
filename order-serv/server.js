require('dotenv').config();
const express = require('express');
const cors = require('cors');
const jwt = require('jsonwebtoken');
const { pool, initDb } = require('./db');
const { connectWithRetry, publish, subscribe } = require('./rabbitmq');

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
  service: 'order-serv',
  hostname: process.env.HOSTNAME || os.hostname(),
}));

function authMiddleware(req, res, next) {
  const header = req.headers.authorization;
  if (!header) return res.status(401).json({ error: 'missing_token' });
  const token = header.replace('Bearer ', '');
  try {
    req.user = jwt.verify(token, JWT_SECRET);
    next();
  } catch {
    res.status(401).json({ error: 'invalid_token' });
  }
}

function requireAdmin(req, res, next) {
  if (!req.user?.isAdmin) return res.status(403).json({ error: 'admin_only' });
  next();
}

app.get('/health', (req, res) => res.json({ status: 'ok', service: 'order-serv' }));

app.get('/orders/:userId', authMiddleware, async (req, res) => {
  // user cuma boleh lihat order miliknya sendiri, kecuali admin
  if (req.user.sub !== req.params.userId && !req.user.isAdmin) {
    return res.status(403).json({ error: 'forbidden' });
  }
  try {
    const { rows: orders } = await pool.query(
      'SELECT * FROM orders WHERE user_id = $1 ORDER BY created_at DESC',
      [req.params.userId]
    );
    res.json(orders);
  } catch (err) {
    console.error(err);
    res.status(500).json({ error: 'internal_error' });
  }
});

// ---------- Admin: lihat history order SEMUA user ----------
app.get('/orders/admin/all', authMiddleware, requireAdmin, async (req, res) => {
  try {
    const { rows } = await pool.query(`
      SELECT o.*, uc.name AS user_name, uc.email AS user_email
      FROM orders o
      LEFT JOIN users_cache uc ON uc.user_id = o.user_id
      ORDER BY o.created_at DESC
    `);
    res.json(rows);
  } catch (err) {
    console.error(err);
    res.status(500).json({ error: 'internal_error' });
  }
});

app.get('/orders/detail/:orderId', authMiddleware, async (req, res) => {
  try {
    const { rows: orderRows } = await pool.query('SELECT * FROM orders WHERE id = $1', [req.params.orderId]);
    if (!orderRows[0]) return res.status(404).json({ error: 'not_found' });
    const { rows: items } = await pool.query('SELECT * FROM order_items WHERE order_id = $1', [req.params.orderId]);
    res.json({ order: orderRows[0], items });
  } catch (err) {
    console.error(err);
    res.status(500).json({ error: 'internal_error' });
  }
});

app.patch('/orders/:orderId/status', authMiddleware, requireAdmin, async (req, res) => {
  const { status } = req.body;
  const allowed = ['created', 'paid', 'shipped', 'completed', 'cancelled'];
  if (!allowed.includes(status)) return res.status(400).json({ error: 'invalid_status' });
  try {
    const { rows } = await pool.query('UPDATE orders SET status = $1 WHERE id = $2 RETURNING *', [status, req.params.orderId]);
    if (!rows[0]) return res.status(404).json({ error: 'not_found' });
    await publish('order.status_updated', rows[0]);
    res.json(rows[0]);
  } catch (err) {
    console.error(err);
    res.status(500).json({ error: 'internal_error' });
  }
});

async function handleCartCheckout(routingKey, payload) {
  const client = await pool.connect();
  try {
    await client.query('BEGIN');

    // Idempotency per checkoutId (pra-fix: pesan tanpa checkoutId -> fallback cart_id).
    const checkoutId = payload.checkoutId || null;
    const existing = checkoutId
      ? await client.query('SELECT * FROM processed_checkouts WHERE checkout_id = $1', [checkoutId])
      : await client.query('SELECT * FROM processed_checkouts WHERE cart_id = $1 AND checkout_id IS NULL', [payload.cartId]);
    if (existing.rows[0]) {
      console.log(`[order-serv] checkout ${checkoutId || payload.cartId} sudah diproses sebelumnya, skip`);
      await client.query('ROLLBACK');
      return;
    }

    const orderRes = await client.query(
      'INSERT INTO orders (user_id, total, status) VALUES ($1,$2,$3) RETURNING *',
      [payload.userId, payload.total, 'created']
    );
    const order = orderRes.rows[0];

    for (const item of payload.items) {
      await client.query(
        `INSERT INTO order_items (order_id, product_id, product_name, price, quantity) VALUES ($1,$2,$3,$4,$5)`,
        [order.id, item.productId, item.productName, item.price, item.quantity]
      );
    }

    await client.query('INSERT INTO processed_checkouts (cart_id, order_id, checkout_id) VALUES ($1,$2,$3)', [payload.cartId, order.id, payload.checkoutId || null]);
    await client.query('COMMIT');

    await publish('order.created', {
      orderId: order.id,
      userId: payload.userId,
      items: payload.items,
      total: payload.total,
    });

    console.log(`[order-serv] order ${order.id} dibuat dari cart ${payload.cartId}`);
  } catch (err) {
    await client.query('ROLLBACK');
    console.error('[order-serv] gagal proses checkout', err);
    throw err;
  } finally {
    client.release();
  }
}

async function handleUserCreated(routingKey, user) {
  await pool.query(
    `INSERT INTO users_cache (user_id, name, email, updated_at)
     VALUES ($1,$2,$3, now())
     ON CONFLICT (user_id) DO UPDATE SET name = EXCLUDED.name, email = EXCLUDED.email, updated_at = now()`,
    [user.id, user.name, user.email]
  );
  console.log(`[order-serv] users_cache upsert ${user.id}`);
}

async function start() {
  await initDb();
  await connectWithRetry();
  await subscribe('order-serv', ['cart.checkout'], handleCartCheckout);
  await subscribe('order-serv-user-created', ['user.created'], handleUserCreated);
  app.listen(PORT, () => console.log(`[order-serv] listening on :${PORT}`));
}

start().catch((err) => {
  console.error('[order-serv] failed to start', err);
  process.exit(1);
});
