const amqp = require('amqplib');
const fs = require('fs');

const EXCHANGE = 'ecomm.events';
// Sesuai rabbitmq.yaml: RABBITMQ_DEFAULT_USER, RABBITMQ_DEFAULT_PASS dari Secret
// Service name di k3s: rabbitmq-service
const AMQP_URL = process.env.AMQP_URL;
const CA_CERT = process.env.AMQP_CA_CERT || '/etc/rabbitmq-tls/ca.crt';
const TLS_OPTIONS = { ca: [fs.readFileSync(CA_CERT)] };

let channel = null;
let connection = null;

async function connectWithRetry(retries = 15, delayMs = 3000) {
  for (let i = 0; i < retries; i++) {
    try {
      connection = await amqp.connect(AMQP_URL, TLS_OPTIONS);
      channel = await connection.createChannel();
      await channel.assertExchange(EXCHANGE, 'topic', { durable: true });
      console.log('[rabbitmq] connected & exchange asserted');

      connection.on('close', () => {
        console.error('[rabbitmq] connection closed, retrying in 5s...');
        channel = null;
        setTimeout(() => connectWithRetry(), 5000);
      });
      connection.on('error', (err) => {
        console.error('[rabbitmq] connection error', err.message);
      });

      return channel;
    } catch (err) {
      console.warn(`[rabbitmq] connect failed (attempt ${i + 1}/${retries}): ${err.message}`);
      await new Promise((r) => setTimeout(r, delayMs));
    }
  }
  throw new Error('[rabbitmq] could not connect after retries');
}

async function publish(routingKey, payload) {
  if (!channel) {
    console.warn('[rabbitmq] channel not ready, dropping event', routingKey);
    return;
  }
  const buf = Buffer.from(JSON.stringify(payload));
  channel.publish(EXCHANGE, routingKey, buf, { persistent: true, contentType: 'application/json' });
  console.log(`[rabbitmq] published ${routingKey}`, payload);
}

async function subscribe(serviceName, routingKeys, handler) {
  if (!channel) throw new Error('[rabbitmq] channel not ready, call connectWithRetry first');
  const queueName = `${serviceName}.queue`;
  await channel.assertQueue(queueName, { durable: true });
  for (const rk of routingKeys) {
    await channel.bindQueue(queueName, EXCHANGE, rk);
  }
  channel.prefetch(10);
  channel.consume(queueName, async (msg) => {
    if (!msg) return;
    try {
      const payload = JSON.parse(msg.content.toString());
      await handler(msg.fields.routingKey, payload);
      channel.ack(msg);
    } catch (err) {
      console.error(`[rabbitmq] handler error for ${msg.fields.routingKey}:`, err.message);
      channel.nack(msg, false, false);
    }
  }, { noAck: false });
  console.log(`[rabbitmq] ${serviceName} subscribed to [${routingKeys.join(', ')}] via ${queueName}`);
}

module.exports = { connectWithRetry, publish, subscribe, EXCHANGE };
