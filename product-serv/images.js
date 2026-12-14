'use strict';
/**
 * Validasi gambar produk (murni, tanpa dependensi eksternal).
 * Aturan: tipe jpeg/png/webp (MIME + magic bytes harus cocok),
 * ukuran maksimum, nama object acak (dibuat di newImageKey, bukan nama asli).
 */
const crypto = require('crypto');

const ALLOWED_TYPES = {
  'image/jpeg': 'jpg',
  'image/png': 'png',
  'image/webp': 'webp',
};

function detectExt(buffer) {
  if (!Buffer.isBuffer(buffer) || buffer.length < 12) return null;
  if (buffer[0] === 0xff && buffer[1] === 0xd8 && buffer[2] === 0xff) return 'jpg';
  if (
    buffer[0] === 0x89 && buffer[1] === 0x50 && buffer[2] === 0x4e &&
    buffer[3] === 0x47 && buffer[4] === 0x0d && buffer[5] === 0x0a &&
    buffer[6] === 0x1a && buffer[7] === 0x0a
  ) return 'png';
  if (
    buffer[0] === 0x52 && buffer[1] === 0x49 && buffer[2] === 0x46 &&
    buffer[3] === 0x46 && buffer[8] === 0x57 && buffer[9] === 0x45 &&
    buffer[10] === 0x42 && buffer[11] === 0x50
  ) return 'webp';
  return null;
}

function validateImage(buffer, mimetype, maxBytes) {
  if (!buffer || buffer.length === 0) {
    const err = new Error('empty_file');
    err.status = 400;
    throw err;
  }
  if (buffer.length > maxBytes) {
    const err = new Error('file_too_large');
    err.status = 413;
    throw err;
  }
  const expectedExt = ALLOWED_TYPES[mimetype];
  if (!expectedExt) {
    const err = new Error('unsupported_type');
    err.status = 400;
    throw err;
  }
  const actualExt = detectExt(buffer);
  // jpeg magic dideteksi sebagai 'jpg' untuk image/jpeg
  if (actualExt !== expectedExt) {
    const err = new Error('content_mismatch');
    err.status = 400;
    throw err;
  }
  return expectedExt;
}

function newImageKey(ext) {
  return `products/${crypto.randomUUID()}.${ext}`;
}

/**
 * SHA-256 heksadesimal dari buffer (TC-03 integritas file).
 * Dihitung saat upload (disimpan di DB) dan saat download (diverifikasi).
 */
function sha256(buffer) {
  return crypto.createHash('sha256').update(buffer).digest('hex');
}

module.exports = { ALLOWED_TYPES, detectExt, validateImage, newImageKey, sha256 };
