const { Pool } = require('pg');

const pool = new Pool({
  host: process.env.DB_HOST || 'order-db',
  port: process.env.DB_PORT || 5432,
  user: process.env.DB_USER,
  password: process.env.DB_PASSWORD,
  database: process.env.DB_NAME || 'order_db',
});

async function initDb() {
  await pool.query(`CREATE EXTENSION IF NOT EXISTS pgcrypto;`);

  await pool.query(`
    CREATE TABLE IF NOT EXISTS orders (
      id         UUID PRIMARY KEY DEFAULT gen_random_uuid(),
      user_id    UUID NOT NULL,
      status     TEXT NOT NULL DEFAULT 'created'
                 CHECK (status IN ('created','paid','shipped','completed','cancelled')),
      total      NUMERIC(12,2) NOT NULL CHECK (total >= 0),
      created_at TIMESTAMPTZ NOT NULL DEFAULT now()
    );
  `);
  await pool.query(`CREATE INDEX IF NOT EXISTS idx_orders_user_id ON orders (user_id);`);

  await pool.query(`
    CREATE TABLE IF NOT EXISTS order_items (
      id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
      order_id     UUID NOT NULL REFERENCES orders(id) ON DELETE CASCADE,
      product_id   UUID NOT NULL,
      product_name TEXT NOT NULL,
      price        NUMERIC(12,2) NOT NULL,
      quantity     INTEGER NOT NULL CHECK (quantity > 0)
    );
  `);
  await pool.query(`CREATE INDEX IF NOT EXISTS idx_order_items_order_id ON order_items (order_id);`);

  await pool.query(`
    CREATE TABLE IF NOT EXISTS processed_checkouts (
      cart_id      UUID PRIMARY KEY,
      order_id     UUID NOT NULL,
      processed_at TIMESTAMPTZ NOT NULL DEFAULT now()
    );
  `);
  // Fix idempotency: kunci per-checkout (baris lama NULL, tidak konflik).
  // cart_id tidak lagi PRIMARY KEY (satu cart bisa checkout berkali-kali).
  await pool.query(`ALTER TABLE processed_checkouts DROP CONSTRAINT IF EXISTS processed_checkouts_pkey;`);
  await pool.query(`ALTER TABLE processed_checkouts ADD COLUMN IF NOT EXISTS checkout_id TEXT;`);
  await pool.query(`CREATE UNIQUE INDEX IF NOT EXISTS idx_processed_checkout_id ON processed_checkouts (checkout_id);`);

  // cache ringan data user (nama/email), disinkronkan dari user-serv via event
  // user.created -- dipakai supaya admin bisa lihat nama pembeli, bukan cuma UUID
  await pool.query(`
    CREATE TABLE IF NOT EXISTS users_cache (
      user_id    UUID PRIMARY KEY,
      name       TEXT NOT NULL,
      email      TEXT NOT NULL,
      updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
    );
  `);

  console.log('[order-serv] DB ready');
}

module.exports = { pool, initDb };
