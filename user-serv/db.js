const { Pool } = require('pg');

const pool = new Pool({
  host: process.env.DB_HOST || 'user-db',
  port: process.env.DB_PORT || 5432,
  user: process.env.DB_USER,
  password: process.env.DB_PASSWORD,
  database: process.env.DB_NAME || 'user_db',
});

async function initDb() {
  await pool.query(`CREATE EXTENSION IF NOT EXISTS pgcrypto;`);

  await pool.query(`
    CREATE TABLE IF NOT EXISTS users (
      id            UUID PRIMARY KEY DEFAULT gen_random_uuid(),
      name          TEXT NOT NULL,
      email         TEXT NOT NULL UNIQUE,
      password_hash TEXT NOT NULL,
      is_admin      BOOLEAN NOT NULL DEFAULT false,
      created_at    TIMESTAMPTZ NOT NULL DEFAULT now()
    );
  `);
  // jaga-jaga kalau tabel users sudah ada duluan dari versi sebelum ada is_admin
  await pool.query(`ALTER TABLE users ADD COLUMN IF NOT EXISTS is_admin BOOLEAN NOT NULL DEFAULT false;`);
  await pool.query(`CREATE INDEX IF NOT EXISTS idx_users_email ON users (email);`);

  await pool.query(`
    CREATE TABLE IF NOT EXISTS user_order_summary (
      user_id          UUID PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
      last_order_id    UUID,
      last_order_total NUMERIC(12,2),
      total_orders     INTEGER NOT NULL DEFAULT 0,
      updated_at       TIMESTAMPTZ NOT NULL DEFAULT now()
    );
  `);

  console.log('[user-serv] DB ready');
}

module.exports = { pool, initDb };
