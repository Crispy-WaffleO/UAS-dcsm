require('dotenv').config();
const express = require('express');
const cors = require('cors');
const jwt = require('jsonwebtoken');
const { pool, initDb, auditLog } = require('./db');
const { connectWithRetry, publish, subscribe } = require('./rabbitmq');
const multer = require('multer');
const { ALLOWED_TYPES, validateImage, newImageKey, sha256 } = require('./images');
const { putImage, getImageBuffer, deleteImage, isNoSuchKey, isNotModified } = require('./s3');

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
const MAX_UPLOAD_BYTES = parseInt(process.env.UPLOAD_MAX_BYTES || '2097152', 10);

// Upload dibatasi di memori multer (maks 2 MiB); serve memakai streaming (tanpa buffer penuh).
const upload = multer({
  storage: multer.memoryStorage(),
  limits: { fileSize: MAX_UPLOAD_BYTES, files: 1 },
  fileFilter: (req, file, cb) => {
    if (ALLOWED_TYPES[file.mimetype]) return cb(null, true);
    const err = new Error('unsupported_type');
    err.status = 400;
    cb(err);
  },
});

const os = require('os');

app.get('/health', (req, res) => res.json({
  status: 'ok',
  service: 'product-serv',
  // process.env.HOSTNAME = nama pod k8s (mis. product-serv-6b4b5d56d6-d4smf)
  // os.hostname() hasilnya sama, dua-duanya dikasih biar jelas
  hostname: process.env.HOSTNAME || os.hostname(),
}));

// Verifikasi token JWT yang diterbitkan oleh user-serv (JWT_SECRET harus sama persis)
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

app.get('/health', (req, res) => res.json({ status: 'ok', service: 'product-serv' }));

app.get('/products', async (req, res) => {
  try {
    const { rows } = await pool.query('SELECT * FROM products ORDER BY created_at DESC');
    res.json(rows);
  } catch (err) {
    console.error(err);
    res.status(500).json({ error: 'internal_error' });
  }
});

app.get('/products/:id', async (req, res) => {
  try {
    const { rows } = await pool.query('SELECT * FROM products WHERE id = $1', [req.params.id]);
    if (!rows[0]) return res.status(404).json({ error: 'not_found' });
    res.json(rows[0]);
  } catch (err) {
    console.error(err);
    res.status(500).json({ error: 'internal_error' });
  }
});

app.post('/products', authMiddleware, requireAdmin, async (req, res) => {
  const { name, description, price, stock } = req.body;
  if (!name || price === undefined) {
    return res.status(400).json({ error: 'name and price are required' });
  }
  try {
    const { rows } = await pool.query(
      `INSERT INTO products (name, description, price, stock) VALUES ($1,$2,$3,$4) RETURNING *`,
      [name, description || null, price, stock || 0]
    );
    const product = rows[0];
    await publish('product.created', product);
    res.status(201).json(product);
  } catch (err) {
    console.error(err);
    res.status(500).json({ error: 'internal_error' });
  }
});

app.put('/products/:id', authMiddleware, requireAdmin, async (req, res) => {
  const { name, description, price, stock } = req.body;
  try {
    const { rows } = await pool.query(
      `UPDATE products SET
        name = COALESCE($1, name),
        description = COALESCE($2, description),
        price = COALESCE($3, price),
        stock = COALESCE($4, stock),
        updated_at = now()
       WHERE id = $5 RETURNING *`,
      [name, description, price, stock, req.params.id]
    );
    if (!rows[0]) return res.status(404).json({ error: 'not_found' });
    const product = rows[0];
    await publish('product.updated', product);
    res.json(product);
  } catch (err) {
    console.error(err);
    res.status(500).json({ error: 'internal_error' });
  }
});

app.delete('/products/:id', authMiddleware, requireAdmin, async (req, res) => {
  try {
    const { rows } = await pool.query('DELETE FROM products WHERE id = $1 RETURNING id', [req.params.id]);
    if (!rows[0]) return res.status(404).json({ error: 'not_found' });
    await publish('product.deleted', { id: req.params.id });
    res.json({ deleted: true, id: req.params.id });
  } catch (err) {
    console.error(err);
    res.status(500).json({ error: 'internal_error' });
  }
});

// ---- Gambar produk (object storage S3) ----

function handleUploadError(err, res) {
  if (!err) return false;
  if (err.code === 'LIMIT_FILE_SIZE') return res.status(413).json({ error: 'file_too_large' }), true;
  const status = err.status || 400;
  return res.status(status).json({ error: err.message || 'invalid_upload' }), true;
}

// POST /products/:id/image — admin only. Body multipart field `image`.
app.post('/products/:id/image', authMiddleware, requireAdmin, (req, res, next) => {
  upload.single('image')(req, res, (err) => {
    if (handleUploadError(err, res)) return;
    next();
  });
}, async (req, res) => {
  try {
    const found = await pool.query('SELECT id, image_key FROM products WHERE id = $1', [req.params.id]);
    if (!found.rows[0]) return res.status(404).json({ error: 'not_found' });
    if (!req.file) return res.status(400).json({ error: 'missing_file' });

    let ext;
    try {
      ext = validateImage(req.file.buffer, req.file.mimetype, MAX_UPLOAD_BYTES);
    } catch (v) {
      return res.status(v.status || 400).json({ error: v.message });
    }

    const key = newImageKey(ext);
    // TC-03: digest dihitung dari bytes yang AKAN disimpan; jadi acuan verifikasi download.
    const digest = sha256(req.file.buffer);
    try {
      await putImage(key, req.file.buffer, req.file.mimetype);
    } catch (e) {
      if (e.status === 503) return res.status(503).json({ error: 's3_not_configured' });
      throw e;
    }

    const oldKey = found.rows[0].image_key;
    try {
      const { rows } = await pool.query(
        'UPDATE products SET image_key = $1, image_sha256 = $2, updated_at = now() WHERE id = $3 RETURNING *',
        [key, digest, req.params.id]
      );
      if (oldKey && oldKey !== key) {
        deleteImage(oldKey).catch((e) => console.warn('[product-serv] gagal hapus objek lama', oldKey, e.message));
      }
      await publish('product.updated', rows[0]);
      await auditLog(req.user?.email || 'unknown', 'upload', key, 'ALLOW');
      res.status(201).json({ id: rows[0].id, image_key: key, sha256: digest });
    } catch (dbErr) {
      // DB gagal: hapus objek yatim agar tidak menumpuk di bucket
      deleteImage(key).catch(() => {});
      throw dbErr;
    }
  } catch (err) {
    console.error(err);
    res.status(500).json({ error: 'internal_error' });
  }
});

// GET /products/:id/image — publik. TC-03: bytes dari S3 di-hash ulang dan
// dibandingkan dengan image_sha256 di DB; TIDAK COCOK -> 409 + INTEGRITY_FAIL,
// bytes rusak TIDAK PERNAH di-serve. Mendukung If-None-Match -> 304
// (304 = cache klien diasumsikan terverifikasi saat pertama diunduh).
app.get('/products/:id/image', async (req, res) => {
  try {
    const { rows } = await pool.query('SELECT image_key, image_sha256 FROM products WHERE id = $1', [req.params.id]);
    if (!rows[0]) {
      await auditLog('anonymous', 'download', `(product ${req.params.id})`, 'DENY');
      return res.status(404).json({ error: 'not_found' });
    }
    if (!rows[0].image_key) {
      await auditLog('anonymous', 'download', `(product ${req.params.id})`, 'DENY');
      return res.status(404).json({ error: 'image_missing' });
    }

    const key = rows[0].image_key;
    let obj;
    try {
      obj = await getImageBuffer(key, req.headers['if-none-match']);
    } catch (e) {
      if (isNotModified(e)) return res.status(304).end();
      if (isNoSuchKey(e)) {
        await auditLog('anonymous', 'download', key, 'DENY');
        return res.status(404).json({ error: 'image_missing' });
      }
      if (e.status === 503) return res.status(503).json({ error: 's3_not_configured' });
      throw e;
    }

    const actual = sha256(obj.buffer);
    if (!rows[0].image_sha256) {
      // Baris lama (pra-TC-03): self-heal — jadikan bytes S3 saat ini sebagai acuan.
      await pool.query('UPDATE products SET image_sha256 = $1 WHERE image_key = $2', [actual, key]);
    } else if (actual !== rows[0].image_sha256) {
      await auditLog('anonymous', 'download', key, 'INTEGRITY_FAIL');
      console.error(`[product-serv] INTEGRITY_FAIL ${key} (db=${rows[0].image_sha256} s3=${actual})`);
      return res.status(409).json({ error: 'integrity_mismatch' });
    }
    await auditLog('anonymous', 'download', key, 'ALLOW');

    if (obj.contentType) res.set('Content-Type', obj.contentType);
    res.set('Content-Length', String(obj.buffer.length));
    if (obj.etag) res.set('ETag', obj.etag);
    // Key acak per konten -> aman di-cache lama + immutable
    res.set('Cache-Control', 'public, max-age=86400, immutable');
    res.send(obj.buffer);
  } catch (err) {
    console.error(err);
    if (!res.headersSent) res.status(500).json({ error: 'internal_error' });
  }
});

// DELETE /products/:id/image — admin only.
app.delete('/products/:id/image', authMiddleware, requireAdmin, async (req, res) => {
  try {
    const { rows } = await pool.query('SELECT image_key FROM products WHERE id = $1', [req.params.id]);
    if (!rows[0]) return res.status(404).json({ error: 'not_found' });
    if (!rows[0].image_key) return res.status(404).json({ error: 'image_missing' });

    const key = rows[0].image_key;
    try {
      await deleteImage(key);
    } catch (e) {
      if (!isNoSuchKey(e)) throw e;
    }
    const updated = await pool.query(
      'UPDATE products SET image_key = NULL, image_sha256 = NULL, updated_at = now() WHERE id = $1 RETURNING *',
      [req.params.id]
    );
    await publish('product.updated', updated.rows[0]);
    res.json({ deleted: true, id: req.params.id });
  } catch (err) {
    console.error(err);
    res.status(500).json({ error: 'internal_error' });
  }
});

async function handleOrderCreated(routingKey, payload) {
  for (const item of payload.items) {
    const { rows } = await pool.query(
      `UPDATE products SET stock = GREATEST(stock - $1, 0), updated_at = now()
       WHERE id = $2 RETURNING *`,
      [item.quantity, item.productId]
    );
    if (rows[0]) {
      await publish('product.updated', rows[0]);
      console.log(`[product-serv] stock produk ${item.productId} dikurangi ${item.quantity}`);
    } else {
      console.warn(`[product-serv] produk ${item.productId} tidak ditemukan saat kurangi stock`);
    }
  }
}

async function start() {
  await initDb();
  await connectWithRetry();
  await subscribe('product-serv', ['order.created'], handleOrderCreated);
  app.listen(PORT, () => console.log(`[product-serv] listening on :${PORT}`));
}

start().catch((err) => {
  console.error('[product-serv] failed to start', err);
  process.exit(1);
});
