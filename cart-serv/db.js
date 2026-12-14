const { Pool } = require('pg');

const pool = new Pool({
  host: process.env.DB_HOST || 'cart-db',
  port: process.env.DB_PORT || 5432,
  user: process.env.DB_USER,
  password: process.env.DB_PASSWORD,
  database: process.env.DB_NAME || 'cart_db',
});

async function initDb() {
  await pool.query(`CREATE EXTENSION IF NOT EXISTS pgcrypto;`);

  // cache lokal dari product-serv, disinkronkan via RabbitMQ
  await pool.query(`
    CREATE TABLE IF NOT EXISTS product_cache (
      product_id UUID PRIMARY KEY,
      name       TEXT NOT NULL,
      price      NUMERIC(12,2) NOT NULL,
      stock      INTEGER NOT NULL DEFAULT 0,
      updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
    );
  `);

  await pool.query(`
    CREATE TABLE IF NOT EXISTS carts (
      id         UUID PRIMARY KEY DEFAULT gen_random_uuid(),
      user_id    UUID NOT NULL UNIQUE,
      created_at TIMESTAMPTZ NOT NULL DEFAULT now()
    );
  `);

  await pool.query(`
    CREATE TABLE IF NOT EXISTS cart_items (
      id            UUID PRIMARY KEY DEFAULT gen_random_uuid(),
      cart_id       UUID NOT NULL REFERENCES carts(id) ON DELETE CASCADE,
      product_id    UUID NOT NULL,
      product_name  TEXT NOT NULL,
      product_price NUMERIC(12,2) NOT NULL,
      quantity      INTEGER NOT NULL DEFAULT 1 CHECK (quantity > 0),
      UNIQUE (cart_id, product_id)
    );
  `);
  await pool.query(`CREATE INDEX IF NOT EXISTS idx_cart_items_cart_id ON cart_items (cart_id);`);

  console.log('[cart-serv] DB ready');
}

module.exports = { pool, initDb };
