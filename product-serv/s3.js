'use strict';
/**
 * Klien S3 (MicroCeph RGW). Konfigurasi 100% dari environment
 * (disuntik dari K8s Secret `product-s3` saat deploy).
 */
const { S3Client, PutObjectCommand, GetObjectCommand, DeleteObjectCommand } = require('@aws-sdk/client-s3');

let client = null;

function getConfig() {
  const endpoint = process.env.S3_ENDPOINT;
  const bucket = process.env.S3_BUCKET;
  const region = process.env.S3_REGION || 'default';
  const accessKeyId = process.env.AWS_ACCESS_KEY_ID;
  const secretAccessKey = process.env.AWS_SECRET_ACCESS_KEY;
  if (!endpoint || !bucket || !accessKeyId || !secretAccessKey) {
    const err = new Error('s3_not_configured');
    err.status = 503;
    throw err;
  }
  return { endpoint, bucket, region, accessKeyId, secretAccessKey };
}

function getClient() {
  getConfig(); // validasi env tiap panggil agar error jelas
  if (!client) {
    const c = getConfig();
    client = new S3Client({
      endpoint: c.endpoint,
      region: c.region,
      credentials: { accessKeyId: c.accessKeyId, secretAccessKey: c.secretAccessKey },
      forcePathStyle: true,
    });
  }
  return client;
}

async function putImage(key, buffer, contentType) {
  const { bucket } = getConfig();
  await getClient().send(new PutObjectCommand({
    Bucket: bucket, Key: key, Body: buffer, ContentType: contentType,
  }));
}

async function getImageStream(key, ifNoneMatch) {
  const { bucket } = getConfig();
  const params = { Bucket: bucket, Key: key };
  if (ifNoneMatch) params.IfNoneMatch = ifNoneMatch;
  const out = await getClient().send(new GetObjectCommand(params));
  return {
    stream: out.Body, // Readable (NodeHttpHandler) -> di-pipe ke response
    contentType: out.ContentType,
    contentLength: out.ContentLength,
    etag: out.ETag,
  };
}

/**
 * Ambil SELURUH bytes objek ke memori (gambar produk <= 2 MiB, aman).
 * Dipakai jalur download TC-03 agar SHA-256 bisa dihitung sebelum serve.
 */
async function getImageBuffer(key, ifNoneMatch) {
  const obj = await getImageStream(key, ifNoneMatch);
  const chunks = [];
  for await (const chunk of obj.stream) chunks.push(chunk);
  return {
    buffer: Buffer.concat(chunks),
    contentType: obj.contentType,
    contentLength: obj.contentLength,
    etag: obj.etag,
  };
}

async function deleteImage(key) {
  const { bucket } = getConfig();
  await getClient().send(new DeleteObjectCommand({ Bucket: bucket, Key: key }));
}

function isNoSuchKey(err) {
  return err && (err.name === 'NoSuchKey' || err.$metadata?.httpStatusCode === 404);
}

function isNotModified(err) {
  return err && (err.name === 'NotModified' || err.$metadata?.httpStatusCode === 304);
}

module.exports = { getConfig, putImage, getImageStream, getImageBuffer, deleteImage, isNoSuchKey, isNotModified };
