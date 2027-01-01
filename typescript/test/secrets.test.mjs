// MIT License
// Copyright (c) 2026 FOG Project
//
// The operations whose answer holds a secret, and the agent operations.

import assert from 'node:assert/strict';
import { test } from 'node:test';
import { inspect } from 'node:util';
import { posts } from '../dist/generated/rules.js';
import { FogApiError, FogConnectionError, FogError } from '../dist/index.js';
import { client, drop, fakeClock, json, page, problem, stub } from './stub.mjs';

const SECRET = 'whsec_not_to_be_shown';
const issued = () => json(201, { id: 3, secret: SECRET, pin: SECRET, token: SECRET });
const answers = [
  ['/webhooks', 'secret', (fog, options) => fog.webhooks.create({ url: 'https://example.com/in' }, options)],
  ['/webhooks/3/actions/rotate-secret', 'secret', (fog, options) => fog.webhooks.rotateSecret(3, options)],
  ['/boot-pins', 'pin', (fog, options) => fog.bootPins.create({ imageId: 1 }, options)],
  ['/agent-tokens', 'token', (fog, options) =>
    fog.agentTokens.create({ name: 'a', expiresTime: '2030-01-01T00:00:00Z' }, options)],
  ['/webhooks', 'secret', (fog, options) =>
    fog.request('POST', '/webhooks', { body: { url: 'https://example.com/in' }, ...options })],
  ['/webhooks', 'secret', (fog, options) =>
    fog.resource('/webhooks').create({ url: 'https://example.com/in' }, options)],
];
// The document says which of them take no key. It can be none.
const refuses = (path) => posts.keyless.includes(path.replace('/3/', '/{id}/'));
const keyless = answers.filter(([path]) => refuses(path));

test('RT-4 a POST that answers with a secret sends a key when the document lists one', async (t) => {
  for (const [path, , call] of answers.filter(([one]) => !refuses(one))) {
    const server = await stub(t, drop, issued);
    await call(client(server), { idempotencyKey: 'mine' });
    assert.deepEqual(server.requests.map((r) => r.headers['idempotency-key']), ['mine', 'mine'], path);
  }
});

test('RT-9 a POST the document lists no key on sends none', async (t) => {
  for (const [path, , call] of keyless) {
    for (const options of [undefined, { idempotencyKey: false }]) {
      const server = await stub(t, issued);
      await call(client(server), options);
      assert.equal(server.requests[0].url, `/fog/api/v2${path}`);
      assert.equal(server.requests[0].headers['idempotency-key'], undefined, path);
    }
  }
});

test('RT-9 a key the caller gives is refused, and nothing is sent', async (t) => {
  for (const [path, , call] of keyless) {
    for (const options of [{ idempotencyKey: 'mine' }, { headers: { 'Idempotency-Key': 'mine' } }]) {
      const server = await stub(t, issued);
      await assert.rejects(call(client(server), options),
        (error) => error instanceof FogError && /takes no Idempotency-Key/.test(error.message), path);
      assert.equal(server.requests.length, 0);
    }
  }
});

test('RT-9 a path with escapes is read as the server reads it', { skip: !refuses('/webhooks') }, async (t) => {
  const server = await stub(t, () => json(201, {}));
  await assert.rejects(client(server).request('POST', '/%77ebhooks', { body: {}, idempotencyKey: 'mine' }),
    (error) => error instanceof FogError && /takes no Idempotency-Key/.test(error.message));
  assert.equal(server.requests.length, 0);
});

test('RT-9 a lost connection and a 5xx are not retried', async (t) => {
  for (const [path, , call] of keyless) {
    for (const failure of [drop, () => problem(500, 'server.internal'), () => problem(503, 'server.unavailable')]) {
      const server = await stub(t, failure, issued);
      await assert.rejects(call(client(server)), (error) =>
        (error instanceof FogApiError || error instanceof FogConnectionError) && error.idempotencyKey === undefined);
      assert.equal(server.requests.length, 1, path);
    }
  }
});

test('RT-9 a 429, and a 503 with Retry-After, are retried', async (t) => {
  for (const [path, , call] of keyless) {
    for (const [failure, wait] of [
      [() => problem(429, 'rate_limit.exceeded'), 500],
      [() => problem(503, 'server.unavailable', { 'retry-after': '3' }), 3000],
    ]) {
      const server = await stub(t, failure, issued);
      const clock = fakeClock();
      await call(client(server, { clock }));
      assert.equal(server.requests.length, 2, path);
      assert.deepEqual(clock.sleeps, [wait]);
    }
  }
});

test('DT-8 inspect() shows no secret, and the field still holds it', async (t) => {
  for (const [path, field, call] of answers) {
    const server = await stub(t, () => json(201, { id: 3, [field]: SECRET }));
    const answer = await call(client(server));
    assert.equal(answer.data[field], SECRET, path);
    assert.doesNotMatch(inspect(answer, { depth: 9 }), new RegExp(SECRET), path);
    assert.match(inspect(answer.data), /redacted/);
    assert.match(JSON.stringify(answer.data), new RegExp(SECRET));
    // console.dir() turns the inspect hook off, and console.table() reads keys.
    assert.doesNotMatch(inspect(answer.data, { customInspect: false, depth: 9 }), new RegExp(SECRET), path);
    assert.ok(!Object.keys(answer.data).includes(field), path);
  }
});

test('DT-8 an answer that is not JSON keeps no body', async (t) => {
  const server = await stub(t, () => ({
    status: 201, headers: { 'content-type': 'application/json' }, body: `{"secret":"${SECRET}"`,
  }));
  await assert.rejects(client(server).webhooks.create({ url: 'https://example.com/in' }), (error) => {
    assert.equal(error.body, '');
    assert.doesNotMatch(inspect(error, { depth: 9 }), new RegExp(SECRET));
    return true;
  });
});

test('the agent operations reach their paths', async (t) => {
  const decided = () => json(200, { id: 2, hostId: 5, state: 'issued' });
  const gone = () => ({ status: 204, headers: {} });
  const server = await stub(t, () => page([{ id: 2 }]), decided, decided, () => page([{ id: 4 }]), gone, gone, gone);
  const fog = client(server);
  for await (const row of fog.agentEnrollments.list()) assert.equal(row.id, 2);
  assert.equal((await fog.agentEnrollments.approve(2)).data.hostId, 5);
  await fog.agentEnrollments.deny(2);
  for await (const row of fog.agentTokens.list()) assert.equal(row.id, 4);
  await fog.agentTokens.delete(4);
  await fog.bootPins.delete(6);
  await fog.hosts.removeAgentSeat(5, { os: 'linux' });
  assert.deepEqual(server.requests.map((r) => `${r.method} ${r.url.slice('/fog/api/v2'.length)}`), [
    'GET /agent-enrollments',
    'POST /agent-enrollments/2/actions/approve',
    'POST /agent-enrollments/2/actions/deny',
    'GET /agent-tokens',
    'DELETE /agent-tokens/4',
    'DELETE /boot-pins/6',
    'POST /hosts/5/actions/remove-agent-seat',
  ]);
  for (const sent of server.requests.filter((r) => r.method === 'POST')) assert.ok(sent.headers['idempotency-key']);
  assert.equal(server.requests[6].text, '{"os":"linux"}');
});

test('a denied enrollment can be listed and reopened with its version', async (t) => {
  const version = '2:0123456789abcdef0123456789abcdef';
  const server = await stub(t, () => page([{ id: 2, state: 'denied', decisionVersion: version }]),
    () => json(200, { id: 2, hostId: 5, state: 'pending' }));
  const fog = client(server);
  for await (const row of fog.agentEnrollments.list({ filter: { state: 'denied' } })) {
    const answer = await fog.agentEnrollments.allowAgain(row.id, { decisionVersion: row.decisionVersion });
    assert.equal(answer.data.state, 'pending');
  }
  assert.equal(new URL(server.requests[0].url, 'https://fog.example').searchParams.get('filter[state]'), 'denied');
  assert.match(server.requests[1].url, /\/agent-enrollments\/2\/actions\/allow-again$/);
  assert.deepEqual(JSON.parse(server.requests[1].text), { decisionVersion: version });
});
