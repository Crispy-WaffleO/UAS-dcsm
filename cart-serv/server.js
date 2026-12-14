require('dotenv').config();
const express = require('express');
const cors = require('cors');
const jwt = require('jsonwebtoken');
const { randomUUID } = require('crypto');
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

function requireOwnerOrAdmin(req, res, resourceUserId) {
  if (req.user.isAdmin) return true;
  if (req.user.sub === resourceUserId) return true;
  return false;
}

const os = require('os');

app.get('/health', (req, res) => res.json({
  status: 'ok',
  service: 'cart-serv',
  hostname: process.env.HOSTNAME || os.hostname(),
}));

async function getOrCreateCart(userId) {
  const { rows } = await pool.query('SELECT * FROM carts WHERE user_id = $1', [userId]);
  if (rows[0]) return rows[0];
  const created = await pool.query('INSERT INTO carts (user_id) VALUES ($1) RETURNING *', [userId]);
  return created.rows[0];
}

app.get('/cart/:userId', authMiddleware, async (req, res) => {
  if (!requireOwnerOrAdmin(req, res, req.params.userId)) {
    return res.status(403).json({ error: 'forbidden' });
  }
  try {
    const cart = await getOrCreateCart(req.params.userId);
    const { rows: items } = await pool.query('SELECT * FROM cart_items WHERE cart_id = $1', [cart.id]);
    const total = items.reduce((sum, i) => sum + Number(i.product_price) * i.quantity, 0);
    res.json({ cart, items, total });
  } catch (err) {
    console.error(err);
    res.status(500).json({ error: 'internal_error' });
  }
});

app.post('/cart/:userId/items', authMiddleware, async (req, res) => {
  const { productId, quantity } = req.body;
  if (!productId || !quantity || quantity < 1) {
    return res.status(400).json({ error: 'productId and quantity (>=1) are required' });
  }
  try {
    const { rows: cachedRows } = await pool.query('SELECT * FROM product_cache WHERE product_id = $1', [productId]);
    const cached = cachedRows[0];
    if (!cached) {
      return res.status(404).json({ error: 'product_not_found_in_cache', hint: 'produk belum tersinkron dari product-serv' });
    }
    if (cached.stock < quantity) {
      return res.status(409).json({ error: 'insufficient_stock', available: cached.stock });
    }
    const cart = await getOrCreateCart(req.params.userId);
    const { rows } = await pool.query(
      `INSERT INTO cart_items (cart_id, product_id, product_name, product_price, quantity)
       VALUES ($1,$2,$3,$4,$5)
       ON CONFLICT (cart_id, product_id) DO UPDATE SET quantity = cart_items.quantity + EXCLUDED.quantity
       RETURNING *`,
      [cart.id, productId, cached.name, cached.price, quantity]
    );
    res.status(201).json(rows[0]);
  } catch (err) {
    console.error(err);
    res.status(500).json({ error: 'internal_error' });
  }
});

app.delete('/cart/:userId/items/:productId', authMiddleware, async (req, res) => {
  try {
    const cart = await getOrCreateCart(req.params.userId);
    await pool.query('DELETE FROM cart_items WHERE cart_id = $1 AND product_id = $2', [cart.id, req.params.productId]);
    res.json({ deleted: true });
  } catch (err) {
    console.error(err);
    res.status(500).json({ error: 'internal_error' });
  }
});

app.post('/cart/:userId/checkout', authMiddleware, async (req, res) => {
  try {
    const cart = await getOrCreateCart(req.params.userId);
    const { rows: items } = await pool.query('SELECT * FROM cart_items WHERE cart_id = $1', [cart.id]);
    if (items.length === 0) return res.status(400).json({ error: 'cart_empty' });
    const total = items.reduce((sum, i) => sum + Number(i.product_price) * i.quantity, 0);
    const payload = {
      // Idempotency per KLIK checkout (bukan per cart — cart dipakai ulang selamanya).
      checkoutId: randomUUID(),
      cartId: cart.id,
      userId: req.params.userId,
      items: items.map((i) => ({
        productId: i.product_id,
        productName: i.product_name,
        price: Number(i.product_price),
        quantity: i.quantity,
      })),
      total,
    };
    await publish('cart.checkout', payload);
    res.json({ status: 'checkout_submitted', ...payload });
  } catch (err) {
    console.error(err);
    res.status(500).json({ error: 'internal_error' });
  }
});

async function handleProductUpsert(routingKey, product) {
  await pool.query(
    `INSERT INTO product_cache (product_id, name, price, stock, updated_at)
     VALUES ($1,$2,$3,$4, now())
     ON CONFLICT (product_id) DO UPDATE SET
       name = EXCLUDED.name, price = EXCLUDED.price, stock = EXCLUDED.stock, updated_at = now()`,
    [product.id, product.name, product.price, product.stock]
  );
  console.log(`[cart-serv] product_cache upsert ${product.id}`);
}

async function handleProductDeleted(routingKey, payload) {
  await pool.query('DELETE FROM product_cache WHERE product_id = $1', [payload.id]);
}

async function handleUserCreated(routingKey, user) {
  await pool.query('INSERT INTO carts (user_id) VALUES ($1) ON CONFLICT (user_id) DO NOTHING', [user.id]);
}

async function handleOrderCreated(routingKey, payload) {
  await pool.query(
    `DELETE FROM cart_items WHERE cart_id = (SELECT id FROM carts WHERE user_id = $1)`,
    [payload.userId]
  );
  console.log(`[cart-serv] cart user ${payload.userId} dikosongkan setelah order ${payload.orderId}`);
}

async function start() {
  await initDb();
  await connectWithRetry();
  await subscribe('cart-serv', ['product.created', 'product.updated'], handleProductUpsert);
  await subscribe('cart-serv-product-deleted', ['product.deleted'], handleProductDeleted);
  await subscribe('cart-serv-user-created', ['user.created'], handleUserCreated);
  await subscribe('cart-serv-order-created', ['order.created'], handleOrderCreated);
  app.listen(PORT, () => console.log(`[cart-serv] listening on :${PORT}`));
}

start().catch((err) => {
  console.error('[cart-serv] failed to start', err);
  process.exit(1);
});
