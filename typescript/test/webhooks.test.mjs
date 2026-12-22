// MIT License
// Copyright (c) 2026 FOG Project

import assert from 'node:assert/strict';
import { createHmac } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import { isKnownEvent, FogError, FogWebhookSignatureError, verifyWebhook } from '../dist/index.js';

// Signed by the server's own Webhook/Signer.php.
const vectors = JSON.parse(readFileSync(new URL('../../spec/fixtures/webhook-vectors.json', import.meta.url)));
const [one, rotation, unicode, binary] = vectors;
const bytes = (vector) => vector.bodyBase64 ? Buffer.from(vector.bodyBase64, 'base64') : Buffer.from(vector.body);

const headers = (vector, signature = vector.signature) => ({
  'X-FOG-Timestamp': String(vector.timestamp),
  'X-FOG-Delivery': vector.delivery,
  'X-FOG-Signature': signature,
});
const at = (vector, seconds = 0) => ({ now: vector.timestamp + seconds });
const refused = (reason) => (error) => error instanceof FogWebhookSignatureError && error.reason === reason;

test('WH-1 the server\'s signatures pass over timestamp.delivery.body', () => {
  for (const vector of vectors) {
    const event = verifyWebhook(bytes(vector), headers(vector), vector.secrets[0], at(vector));
    assert.equal(event.id, vector.delivery);
  }
  assert.equal(verifyWebhook(unicode.body, new Headers(headers(unicode)), unicode.secrets, at(unicode)).data.description,
    'Caf\u00e9 \u2713 a/b');
  for (const change of [{ body: `${one.body} ` }, { delivery: 'other' }, { timestamp: one.timestamp + 1 }]) {
    const vector = { ...one, ...change };
    assert.throws(() => verifyWebhook(vector.body, headers(vector), one.secrets, at(one)), refused('signature'));
  }
});

test('WH-1 the signature is over the bytes as they arrived, not over decoded text', () => {
  const raw = bytes(binary);
  assert.notDeepEqual(Buffer.from(raw.toString('utf8')), raw, 'the vector must not be valid UTF-8');
  assert.equal(verifyWebhook(new Uint8Array(raw), headers(binary), binary.secrets, at(binary)).type, 'host.updated');
  assert.throws(() => verifyWebhook(raw.toString('utf8'), headers(binary), binary.secrets, at(binary)),
    refused('signature'));
});

test('WH-2 an empty secret is not a key, even for a signature made with it', () => {
  const signature = `v1=${createHmac('sha256', '').update(`${one.timestamp}.${one.delivery}.${one.body}`).digest('hex')}`;
  for (const secrets of ['', [''], ['', 'wrong']]) {
    assert.throws(() => verifyWebhook(one.body, headers(one, signature), secrets, at(one)),
      (error) => error instanceof FogWebhookSignatureError && ['secret', 'signature'].includes(error.reason));
  }
});

test('WH-3 every signature is compared with every secret, a match does not stop it', () => {
  let compares = 0;
  const compare = (a, b) => {
    compares += 1;
    return a.equals(b);
  };
  // The first part matches the first secret.
  const signature = `${rotation.signature},v1=${'0'.repeat(64)}`;
  verifyWebhook(rotation.body, headers(rotation, signature), [...rotation.secrets, 'third'],
    { ...at(rotation), compare });
  assert.equal(compares, 9);
});

test('WH-4 a timestamp that is not digits fails', () => {
  for (const timestamp of ['abc', `${one.timestamp}.5`, ` ${one.timestamp}`, `0x${one.timestamp.toString(16)}`, '1e9']) {
    const signature = `v1=${createHmac('sha256', one.secrets[0])
      .update(`${timestamp}.${one.delivery}.${one.body}`).digest('hex')}`;
    assert.throws(
      () => verifyWebhook(one.body, { ...headers(one, signature), 'X-FOG-Timestamp': timestamp }, one.secrets,
        { ...at(one), tolerance: 1e10 }),
      refused('timestamp'), timestamp);
  }
});

test('WH-4 a tolerance or a now that is not a usable number raises', () => {
  for (const bad of [NaN, -1, Infinity]) {
    assert.throws(() => verifyWebhook(one.body, headers(one), one.secrets, { ...at(one, 10_000), tolerance: bad }),
      FogError);
  }
  assert.throws(() => verifyWebhook(one.body, headers(one), one.secrets, { now: NaN }), FogError);
});

test('WH-2 any part that matches any secret passes, and unknown versions are skipped', () => {
  assert.equal(rotation.signature.split(',').length, 2);
  for (const secret of rotation.secrets) {
    verifyWebhook(rotation.body, headers(rotation), secret, at(rotation));
  }
  verifyWebhook(one.body, headers(one), ['not-it', one.secrets[0]], at(one));
  verifyWebhook(one.body, headers(one, `v2=abc, ${one.signature}`), one.secrets, at(one));
  assert.throws(() => verifyWebhook(one.body, headers(one, one.signature.replace('v1=', 'v2=')), one.secrets, at(one)),
    refused('signature'));
});

test('WH-3 a signature that differs in one character or in length fails', () => {
  const last = one.signature.at(-1) === '0' ? '1' : '0';
  for (const bad of [one.signature.slice(0, -1) + last, one.signature.slice(0, -2), 'v1=', 'v1=zz']) {
    assert.throws(() => verifyWebhook(one.body, headers(one, bad), one.secrets, at(one)), refused('signature'));
  }
});

test('WH-3 the compare that runs is timingSafeEqual', () => {
  const source = readFileSync(new URL('../src/core/webhooks.ts', import.meta.url), 'utf8');
  assert.match(source, /compare = timingSafeEqual \}/);
  assert.doesNotMatch(source, /expected[^\n]*===|\.equals\(/);
});

test('WH-4 a timestamp more than the tolerance away fails, past or future', () => {
  for (const seconds of [300, -300]) verifyWebhook(one.body, headers(one), one.secrets, at(one, seconds));
  for (const seconds of [301, -301]) {
    assert.throws(() => verifyWebhook(one.body, headers(one), one.secrets, at(one, seconds)), refused('timestamp'));
  }
  verifyWebhook(one.body, headers(one), one.secrets, { ...at(one, 500), tolerance: 600 });
});

test('WH-5 it returns the event; a failure names the check and never the signature', () => {
  assert.equal(verifyWebhook(one.body, headers(one), one.secrets, at(one)).type, 'host.created');
  assert.throws(() => verifyWebhook(one.body, {}, one.secrets), refused('headers'));
  assert.throws(() => verifyWebhook(one.body, headers(one), [], at(one)), refused('secret'));
  try {
    verifyWebhook(one.body, headers(one), 'wrong', at(one));
    assert.fail('passed');
  } catch (error) {
    assert.ok(!/[0-9a-f]{32}/.test(`${error.message} ${JSON.stringify(error)}`));
  }
});

test('WH-6 isKnownEvent is true only for a type the document names', () => {
  assert.equal(isKnownEvent({ type: 'host.created' }), true);
  for (const type of ['ext.thing', 'toString', '', undefined]) assert.equal(isKnownEvent({ type }), false);
});
