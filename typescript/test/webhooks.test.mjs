// MIT License
// Copyright (c) 2026 FOG Project

import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import { FogWebhookSignatureError, verifyWebhook } from '../dist/index.js';

// Signed by the server's own Webhook/Signer.php.
const vectors = JSON.parse(readFileSync(new URL('../../spec/fixtures/webhook-vectors.json', import.meta.url)));
const [one, rotation, unicode] = vectors;

const headers = (vector, signature = vector.signature) => ({
  'X-FOG-Timestamp': String(vector.timestamp),
  'X-FOG-Delivery': vector.delivery,
  'X-FOG-Signature': signature,
});
const at = (vector, seconds = 0) => ({ now: (vector.timestamp + seconds) * 1000 });
const refused = (reason) => (error) => error instanceof FogWebhookSignatureError && error.reason === reason;

test('WH-1 the server\'s signatures pass over timestamp.delivery.body', () => {
  for (const vector of vectors) {
    const event = verifyWebhook(Buffer.from(vector.body), headers(vector), vector.secrets[0], at(vector));
    assert.equal(event.id, vector.delivery);
  }
  assert.equal(verifyWebhook(unicode.body, new Headers(headers(unicode)), unicode.secrets, at(unicode)).data.description,
    'Caf\u00e9 \u2713 a/b');
  for (const change of [{ body: `${one.body} ` }, { delivery: 'other' }, { timestamp: one.timestamp + 1 }]) {
    const vector = { ...one, ...change };
    assert.throws(() => verifyWebhook(vector.body, headers(vector), one.secrets, at(one)), refused('signature'));
  }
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

test('WH-3 every compare uses timingSafeEqual', () => {
  const source = readFileSync(new URL('../src/core/webhooks.ts', import.meta.url), 'utf8');
  assert.match(source, /timingSafeEqual\(candidate, expected\)/);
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
