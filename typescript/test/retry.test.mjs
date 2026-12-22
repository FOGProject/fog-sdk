// MIT License
// Copyright (c) 2026 FOG Project

import assert from 'node:assert/strict';
import { test } from 'node:test';
import { FogClient, StaticToken } from '../dist/index.js';
import { client, drop, fakeClock, hang, json, problem, stub } from './stub.mjs';

const UUID4 = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
const ok = () => json(200, { id: 5 });
const busy = () => problem(503, 'server.unavailable');

test('RT-1 429, 503, a dropped connection and a timeout are retried', async (t) => {
  for (const failure of [() => problem(429, 'rate_limit.exceeded'), busy, drop]) {
    const server = await stub(t, failure, ok);
    await client(server).hosts.get(5);
    assert.equal(server.requests.length, 2);
  }
  const server = await stub(t, hang, ok);
  const clock = fakeClock();
  const call = client(server, { clock }).hosts.get(5);
  await server.received(1);
  clock.timers[0].fire();
  await call;
  assert.equal(server.requests.length, 2);
});

test('RT-1 500, 502, 504, 408 and 409 are not retried', async (t) => {
  for (const [status, code] of [
    [500, 'server.internal'], [502, 'x'], [504, 'x'], [408, 'x'], [409, 'request.conflict'],
  ]) {
    const server = await stub(t, () => problem(status, code));
    await assert.rejects(client(server).hosts.get(5), { status });
    assert.equal(server.requests.length, 1, String(status));
  }
});

test('RT-2 two retries by default, with exponential waits less up to 25%', async (t) => {
  for (const [random, waits] of [[0, [500, 1000]], [1, [375, 750]]]) {
    const server = await stub(t, busy);
    const clock = fakeClock();
    await assert.rejects(client(server, { clock, random: () => random }).hosts.get(5));
    assert.equal(server.requests.length, 3);
    assert.deepEqual(clock.sleeps, waits);
  }
});

test('RT-2 the wait stops growing at 8 s', async (t) => {
  const server = await stub(t, busy);
  const clock = fakeClock();
  await assert.rejects(client(server, { clock, maxRetries: 6 }).hosts.get(5));
  assert.deepEqual(clock.sleeps, [500, 1000, 2000, 4000, 8000, 8000]);
});

test('RT-2 the real clock waits before a retry', { timeout: 10_000 }, async (t) => {
  const times = [];
  const server = await stub(t, () => {
    times.push(Date.now());
    return times.length === 1 ? busy() : ok();
  });
  const fog = new FogClient({ baseUrl: server.url, allowHttp: true, credential: new StaticToken('fog_a') });
  await fog.hosts.get(5);
  // The first wait is 500 ms less up to 25%.
  assert.ok(times[1] - times[0] >= 350, String(times[1] - times[0]));
});

test('RT-3 a Retry-After that is past or not understood falls back to the backoff', async (t) => {
  const clock = fakeClock();
  const past = new Date(clock.time - 30_000).toUTCString();
  for (const value of [past, '-5', '1.5', '0x10', '1e3', 'soon', '2027-01-15T08:00:30Z', 'Jan 15 2027']) {
    const server = await stub(t, () => problem(503, 'server.busy', { 'retry-after': value }), ok);
    const own = fakeClock();
    await client(server, { clock: own }).hosts.get(5);
    assert.deepEqual(own.sleeps, [500], value);
  }
});

test('RT-3 a Retry-After of 0 is waited as 0', async (t) => {
  const server = await stub(t, () => problem(503, 'server.busy', { 'retry-after': '0' }), ok);
  const clock = fakeClock();
  await client(server, { clock }).hosts.get(5);
  assert.deepEqual(clock.sleeps, [0]);
});

test('RT-3 Retry-After in seconds or as a date replaces the wait', async (t) => {
  const clock = fakeClock();
  const server = await stub(t,
    () => problem(503, 'server.busy', { 'retry-after': '7' }),
    () => problem(503, 'server.busy', { 'retry-after': new Date(clock.time + 30_000).toUTCString() }),
    ok);
  await client(server, { clock }).hosts.get(5);
  assert.equal(clock.sleeps[0], 7000);
  assert.ok(clock.sleeps[1] > 28_000 && clock.sleeps[1] <= 30_000, String(clock.sleeps[1]));
});

test('RT-3 a Retry-After above 120 s raises the error and does not wait', async (t) => {
  const server = await stub(t, () => problem(429, 'rate_limit.exceeded', { 'retry-after': '121' }));
  const clock = fakeClock();
  await assert.rejects(client(server, { clock }).hosts.get(5), { name: 'FogRateLimitError', retryAfter: 121 });
  assert.equal(server.requests.length, 1);
  assert.deepEqual(clock.sleeps, []);
});

test('RT-3 a Retry-After of 120 s is waited', async (t) => {
  const server = await stub(t, () => problem(503, 'server.busy', { 'retry-after': '120' }), ok);
  const clock = fakeClock();
  await client(server, { clock }).hosts.get(5);
  assert.deepEqual(clock.sleeps, [120_000]);
});

test('RT-4 every attempt of a POST sends one UUID v4 key and the same bytes', async (t) => {
  const server = await stub(t, busy, drop, () => json(201, { id: 9 }));
  await client(server).hosts.create({ name: 'a' });
  const keys = server.requests.map((r) => r.headers['idempotency-key']);
  assert.match(keys[0], UUID4);
  assert.deepEqual(keys, [keys[0], keys[0], keys[0]]);
  assert.ok(server.requests.every((r) => r.bytes.equals(server.requests[0].bytes)));
});

test('RT-4 two POSTs get two keys', async (t) => {
  const server = await stub(t, () => json(201, { id: 9 }));
  const fog = client(server);
  await fog.hosts.create({ name: 'a' });
  await fog.hosts.create({ name: 'a' });
  assert.notEqual(server.requests[0].headers['idempotency-key'], server.requests[1].headers['idempotency-key']);
});

test('RT-4 a multipart upload keeps its boundary and bytes across attempts', async (t) => {
  const server = await stub(t, busy, { status: 204, headers: {}, body: '' });
  await client(server).storageGroups.uploadSnapinFiles(1, {
    'snapinFiles[]': [{ name: 'a.sh', data: new Blob(['echo a']) }],
  });
  const [first, second] = server.requests;
  assert.match(first.headers['content-type'], /^multipart\/form-data; boundary=/);
  assert.equal(second.headers['content-type'], first.headers['content-type']);
  assert.ok(second.bytes.equals(first.bytes));
  assert.match(first.text, /name="snapinFiles\[\]"; filename="a\.sh"/);
});

test('RT-4 the caller can give the key, or turn it off', async (t) => {
  const server = await stub(t, () => json(201, { id: 9 }));
  const fog = client(server);
  await fog.hosts.create({ name: 'a' }, { idempotencyKey: 'mine-1' });
  await fog.hosts.create({ name: 'a' }, { headers: { 'Idempotency-Key': 'mine-2' } });
  await fog.hosts.create({ name: 'a' }, { idempotencyKey: false });
  assert.deepEqual(server.requests.map((r) => r.headers['idempotency-key']), ['mine-1', 'mine-2', undefined]);
});

test('RT-5 a POST without a key is never retried', async (t) => {
  for (const failure of [busy, drop, () => problem(429, 'rate_limit.exceeded')]) {
    const server = await stub(t, failure, ok);
    await assert.rejects(client(server).hosts.create({ name: 'a' }, { idempotencyKey: false }));
    assert.equal(server.requests.length, 1);
  }
});

test('RT-6 409 idempotency.in_progress is retried after Retry-After', async (t) => {
  const server = await stub(t,
    () => problem(409, 'idempotency.in_progress', { 'retry-after': '1' }), () => json(201, { id: 9 }));
  const clock = fakeClock();
  await client(server, { clock }).hosts.create({ name: 'a' });
  assert.deepEqual(clock.sleeps, [1000]);
  assert.equal(server.requests.length, 2);
});

test('RT-7 429 rate_limit.auth_failures is never retried', async (t) => {
  const server = await stub(t, () => problem(429, 'rate_limit.auth_failures', { 'retry-after': '1' }), ok);
  await assert.rejects(client(server).hosts.get(5), { name: 'FogRateLimitError' });
  assert.equal(server.requests.length, 1);
});

test('RT-8 the retry count can be 0, for the client or one call', async (t) => {
  const server = await stub(t, busy);
  await assert.rejects(client(server, { maxRetries: 0 }).hosts.get(5));
  await assert.rejects(client(server).hosts.get(5, { maxRetries: 0 }));
  assert.equal(server.requests.length, 2);
});
