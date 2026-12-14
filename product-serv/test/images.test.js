'use strict';
/**
 * Test unit validasi gambar + key generator.
 * Jalan tanpa DB/S3/rabbitmq: `npm test` / `node --test test/`.
 */
const { describe, it } = require('node:test');
const assert = require('node:assert/strict');
const { detectExt, validateImage, newImageKey, sha256, ALLOWED_TYPES } = require('../images');

const MAX = 2 * 1024 * 1024;

function buf(head, size = 64) {
  const b = Buffer.alloc(size, 0);
  Buffer.from(head).copy(b);
  return b;
}
// PNG: 8-byte signature | JPEG: FFD8FF | WEBP: RIFF....WEBP
const PNG = buf([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
const JPG = buf([0xff, 0xd8, 0xff, 0xe0]);
const WEBP = buf([0x52, 0x49, 0x46, 0x46, 0x00, 0x00, 0x00, 0x00, 0x57, 0x45, 0x42, 0x50]);
const GIF = buf([0x47, 0x49, 0x46, 0x38, 0x39, 0x61]); // GIF89a

describe('detectExt (magic bytes)', () => {
  it('mengenali png/jpeg/webp', () => {
    assert.equal(detectExt(PNG), 'png');
    assert.equal(detectExt(JPG), 'jpg');
    assert.equal(detectExt(WEBP), 'webp');
  });
  it('menolak gif dan buffer pendek', () => {
    assert.equal(detectExt(GIF), null);
    assert.equal(detectExt(Buffer.alloc(4)), null);
  });
});

describe('validateImage', () => {
  it('menerima pasangan MIME+konten yang cocok', () => {
    assert.equal(validateImage(PNG, 'image/png', MAX), 'png');
    assert.equal(validateImage(JPG, 'image/jpeg', MAX), 'jpg');
    assert.equal(validateImage(WEBP, 'image/webp', MAX), 'webp');
  });
  it('menolak spoofing (MIME png berisi jpeg)', () => {
    assert.throws(() => validateImage(JPG, 'image/png', MAX), /content_mismatch/);
  });
  it('menolak tipe tak diizinkan (gif)', () => {
    assert.throws(() => validateImage(GIF, 'image/gif', MAX), /unsupported_type/);
  });
  it('menolak file melebihi batas', () => {
    assert.throws(() => validateImage(PNG, 'image/png', 10), /file_too_large/);
  });
  it('menolak file kosong', () => {
    assert.throws(() => validateImage(Buffer.alloc(0), 'image/png', MAX), /empty_file/);
  });
});

describe('newImageKey', () => {
  it('acak, ber-prefix products/, dan tidak memakai nama asli', () => {
    const a = newImageKey('jpg');
    const b = newImageKey('jpg');
    assert.match(a, /^products\/[0-9a-f-]{36}\.jpg$/);
    assert.notEqual(a, b);
    assert.ok(!a.includes('asli') && !a.includes('upload'));
  });
  it('hanya tipe yang diizinkan yang punya mapping', () => {
    assert.deepEqual(Object.keys(ALLOWED_TYPES).sort(), ['image/jpeg', 'image/png', 'image/webp']);
  });
});

describe('sha256 (TC-03 integritas)', () => {
  it('vektor NIST "abc" -> ba7816bf...', () => {
    assert.equal(
      sha256(Buffer.from('abc')),
      'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'
    );
  });
  it('satu bit berubah -> digest berbeda (tampering terdeteksi)', () => {
    const a = sha256(PNG);
    const rusak = Buffer.from(PNG); rusak[20] ^= 0x01;
    assert.notEqual(sha256(rusak), a);
  });
  it('deterministik untuk input sama', () => {
    assert.equal(sha256(JPG), sha256(Buffer.from(JPG)));
  });
});
