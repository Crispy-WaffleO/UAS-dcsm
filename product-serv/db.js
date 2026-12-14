const { Pool } = require('pg');

const pool = new Pool({
  host: process.env.DB_HOST || 'product-db',
  port: process.env.DB_PORT || 5432,
  user: process.env.DB_USER,
  password: process.env.DB_PASSWORD,
  database: process.env.DB_NAME || 'product_db',
});

async function initDb() {
  await pool.query(`CREATE EXTENSION IF NOT EXISTS pgcrypto;`);

  await pool.query(`
    CREATE TABLE IF NOT EXISTS products (
      id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
      name        TEXT NOT NULL,
      description TEXT,
      price       NUMERIC(12,2) NOT NULL CHECK (price >= 0),
      stock       INTEGER NOT NULL DEFAULT 0 CHECK (stock >= 0),
      created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
      updated_at  TIMESTAMPTZ NOT NULL DEFAULT now()
    );
  `);
  await pool.query(`CREATE INDEX IF NOT EXISTS idx_products_name ON products (name);`);
  // Tahap-4: kolom object key gambar S3 (nullable, backward-compatible).
  // Hanya menyimpan key (mis. products/<uuid>.jpg), bukan nama file asli.
  await pool.query(`ALTER TABLE products ADD COLUMN IF NOT EXISTS image_key TEXT;`);
  // TC-03: digest SHA-256 (hex) dari bytes yang di-upload; diverifikasi tiap download.
  await pool.query(`ALTER TABLE products ADD COLUMN IF NOT EXISTS image_sha256 TEXT;`);

  // TC-03: audit log append-only (ditulis oleh app, TANPA endpoint hapus/ubah).
  // result: ALLOW (simpan/serve OK) | DENY (request ditolak: tak ada produk/gambar)
  //         | INTEGRITY_FAIL (hash S3 != hash DB -> bytes DITOLAK, tidak di-serve).
  await pool.query(`
    CREATE TABLE IF NOT EXISTS image_audit_log (
      id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
      ts          TIMESTAMPTZ NOT NULL DEFAULT now(),
      username    TEXT NOT NULL,
      action      TEXT NOT NULL CHECK (action IN ('upload','download')),
      object_key  TEXT NOT NULL,
      result      TEXT NOT NULL CHECK (result IN ('ALLOW','DENY','INTEGRITY_FAIL'))
    );
  `);
  await pool.query(`CREATE INDEX IF NOT EXISTS idx_audit_object_key ON image_audit_log (object_key);`);
  await pool.query(`CREATE INDEX IF NOT EXISTS idx_audit_ts ON image_audit_log (ts DESC);`);
  await pool.query(`ALTER TABLE image_audit_log ADD COLUMN IF NOT EXISTS hash_prev TEXT;`);
  await pool.query(`ALTER TABLE image_audit_log ADD COLUMN IF NOT EXISTS hash_row TEXT;`);

  console.log('[product-serv] DB ready');
}

/**
 * Tulis satu baris audit (best-effort: kegagalan audit tidak menggagalkan request,
 * tapi dicetak ke stderr agar terlihat di log pod).
 */
const crypto = require('crypto');

let lastHash = '';

async function getLastHash() {
  try {
    const { rows } = await pool.query(
      'SELECT hash_row FROM image_audit_log ORDER BY ts DESC, id DESC LIMIT 1'
    );
    if (rows[0] && rows[0].hash_row) return rows[0].hash_row;
  } catch (e) {
    // tabel mungkin belum punya hash_row saat pertama kali
  }
  return '';
}

async function auditLog(username, action, objectKey, result) {
  try {
    const prev = await getLastHash();
    const payload = prev + '|' + new Date().toISOString() + '|' + username + '|' + action + '|' + objectKey + '|' + result;
    const hash = crypto.createHash('sha256').update(payload).digest('hex');
    await pool.query(
      `INSERT INTO image_audit_log (username, action, object_key, result, hash_prev, hash_row)
       VALUES ($1, $2, $3, $4, $5, $6)`,
      [username, action, objectKey, result, prev, hash]
    );
    lastHash = hash;
  } catch (e) {
    console.error('[product-serv] audit log gagal', e.message);
  }
}

module.exports = { pool, initDb, auditLog };
