// MIT License
// Copyright (c) 2026 FOG Project
//
// Lost answers, failed refreshes, and input that cannot be sent.

import assert from 'node:assert/strict';
import { test } from 'node:test';
import {
  ClientCredentials, FogAuthenticationError, FogError, FogNotFoundError, FogPreconditionFailedError,
} from '../dist/index.js';
import { client, drop, fakeClock, json, page, problem, stub } from './stub.mjs';

const host = (tag, description = 'a', name = 'lab01') => json(200, { id: 5, name, description }, { etag: tag });
const stale = () => problem(412, 'request.precondition_failed');
const gone = () => problem(404, 'host.not_found');
const all = async (iterable) => {
  for await (const item of iterable) void item;
};

const change = () => {
  const calls = [];
  const apply = (current) => {
    calls.push(current.description);
    return { description: `${current.description}!` };
  };
  return { calls, apply };
};
const methods = (server) => server.requests.map((r) => r.method);

test('DT-4 a patch that was saved but whose answer was lost succeeds, and change runs once', async (t) => {
  for (const preconditionRetries of [0, 3]) {
    const server = await stub(t, host('"v1"'), drop, stale, host('"v2"', 'a!'));
    const { calls, apply } = change();
    const saved = await client(server).hosts.modify(5, apply, { preconditionRetries });
    assert.deepEqual(methods(server), ['GET', 'PATCH', 'PATCH', 'GET']);
    assert.deepEqual([saved.data.description, saved.etag, calls], ['a!', '"v2"', ['a']]);
  }
});

test('DT-4 after a lost answer, change does not run again on a field that moved', async (t) => {
  // The server stored the value in another form, so it cannot be told apart.
  const server = await stub(t, host('"v1"'), drop, stale, host('"v2"', 'A!'));
  const { calls, apply } = change();
  await assert.rejects(client(server).hosts.modify(5, apply, { preconditionRetries: 3 }), FogPreconditionFailedError);
  assert.deepEqual(calls, ['a']);
  assert.equal(server.requests.length, 4);
});

test('DT-4 after a lost answer, change runs again when its fields did not move', async (t) => {
  // Another writer changed the name only, so nothing of this patch was saved.
  const server = await stub(t, host('"v1"'), drop, stale, host('"v2"', 'a', 'other'), host('"v3"', 'a!', 'other'));
  const { calls, apply } = change();
  const saved = await client(server).hosts.modify(5, apply, { preconditionRetries: 1 });
  assert.deepEqual([calls, saved.etag], [['a', 'a'], '"v3"']);
  assert.equal(server.requests.at(-1).headers['if-match'], '"v2"');
});

test('DT-4 a 412 whose object already holds what was sent is a success', async (t) => {
  const server = await stub(t, host('"v1"'), stale, host('"v2"', 'a!'));
  const { calls, apply } = change();
  const saved = await client(server).hosts.modify(5, apply);
  assert.deepEqual([saved.status, saved.etag, calls.length], [200, '"v2"', 1]);
});

test('RT-1 a DELETE sent again after a lost answer succeeds on 404', async (t) => {
  for (const act of [(fog) => fog.hosts.delete(5), (fog) => fog.request('DELETE', '/hosts/5')]) {
    const server = await stub(t, drop, gone);
    const found = await act(client(server));
    assert.deepEqual([found.status, found.data], [404, undefined]);
    assert.equal(server.requests.length, 2);
  }
});

test('RT-1 a 404 on the first attempt of a DELETE, or after a 503, still raises', async (t) => {
  for (const answers of [[gone], [() => problem(503, 'server.busy'), gone]]) {
    const server = await stub(t, ...answers);
    await assert.rejects(client(server).hosts.delete(5), FogNotFoundError);
  }
  const server = await stub(t, drop, gone);
  await assert.rejects(client(server).hosts.get(5), FogNotFoundError);
});

const token = (value, expires) =>
  json(200, { access_token: value, token_type: 'Bearer', ...(expires === undefined ? {} : { expires_in: expires }) });
const isToken = (request) => request.url.endsWith('/oauth/token');
const asked = (server) => server.requests.filter(isToken).length;
const bearer = (server) => server.requests.filter((r) => !isToken(r)).map((r) => r.headers.authorization.slice(7));

// Token requests get the next of `tokens`, the last one repeating.
const oauth = async (t, tokens, api = () => json(200, { id: 5 })) => {
  let next = 0;
  const server = await stub(t, (request) => {
    if (!isToken(request)) return api(request);
    const answer = tokens[Math.min(next++, tokens.length - 1)];
    return typeof answer === 'function' ? answer(request) : answer;
  });
  const clock = fakeClock();
  const fog = client(server, { clock, credential: new ClientCredentials('id', 'secret') });
  return { server, clock, fog };
};

const down = () => problem(503, 'server.unavailable');
const badClient = { status: 401, headers: {}, body: '{"error":"invalid_client"}' };

test('CR-4 a failed early refresh uses the held token while it is valid, then raises', async (t) => {
  const { server, clock, fog } = await oauth(t, [token('at-1', 3600), down]);
  await fog.hosts.get(5);
  clock.time += 3_400_000;
  await fog.hosts.get(5);
  assert.deepEqual(bearer(server), ['at-1', 'at-1']);
  assert.ok(asked(server) > 1);
  clock.time += 200_000;
  await assert.rejects(fog.hosts.get(5), { status: 503 });
});

test('CR-4 a client refused at the early refresh is not asked again until the token ends', async (t) => {
  for (const refusal of [badClient, () => problem(429, 'rate_limit.auth_failures')]) {
    const { server, clock, fog } = await oauth(t, [token('at-1', 3600), refusal]);
    await fog.hosts.get(5);
    clock.time += 3_400_000;
    await fog.hosts.get(5);
    await fog.hosts.get(5);
    assert.equal(asked(server), 2);
    assert.deepEqual(bearer(server), ['at-1', 'at-1', 'at-1']);
  }
});

test('CR-4 a token the server refused is not used when its refresh fails', async (t) => {
  const { fog } = await oauth(t, [token('at-1', 3600), down], () => problem(401, 'auth.token_revoked'));
  await assert.rejects(fog.hosts.get(5), { status: 503 });
});

test('CR-4 a numeric string expires_in is a number', async (t) => {
  const { server, clock, fog } = await oauth(t, [token('at-1', '120'), token('at-2', '120')]);
  await fog.hosts.get(5);
  clock.time += 60_000;
  await fog.hosts.get(5);
  assert.deepEqual(bearer(server), ['at-1', 'at-2']);
});

test('CR-4 the lifetime counts from when the token was asked for', async (t) => {
  let clock;
  const slow = () => {
    clock.time += 100_000;
    return token('at-1', 3600);
  };
  const made = await oauth(t, [slow, token('at-2', 3600)]);
  clock = made.clock;
  const start = clock.time;
  await made.fog.hosts.get(5);
  clock.time = start + 3_300_000 - 1;
  await made.fog.hosts.get(5);
  clock.time = start + 3_300_000;
  await made.fog.hosts.get(5);
  assert.deepEqual(bearer(made.server), ['at-1', 'at-1', 'at-2']);
});

test('CR-4 a token with no expires_in is kept', async (t) => {
  const { server, clock, fog } = await oauth(t, [token('at-1'), token('at-2')]);
  await fog.hosts.get(5);
  clock.time += 1e12;
  await fog.hosts.get(5);
  assert.deepEqual(bearer(server), ['at-1', 'at-1']);
});

test('CR-5 a late 401 on an old token does not throw away the new one', async () => {
  let issued = 0;
  const credential = new ClientCredentials('id', 'secret');
  const context = (rejected) => ({
    rejected,
    tokenUrl: 'https://fog.example.com/fog/api/v1/oauth/token',
    now: () => 0,
    post: async () => ({
      status: 200, headers: new Headers(), text: `{"access_token":"at-${++issued}","expires_in":3600}`,
    }),
  });
  assert.equal(await credential.getToken(context()), 'at-1');
  assert.equal(await credential.getToken(context('at-1')), 'at-2');
  assert.equal(await credential.getToken(context('at-1')), 'at-2');
  assert.equal(issued, 2);
});

test('CR-5 one caller\'s abort leaves the shared refresh to the others', { timeout: 10_000 }, async (t) => {
  let release;
  const held = new Promise((resolve) => { release = resolve; });
  const { server, fog } = await oauth(t, [async () => {
    await held;
    return token('at-1', 3600);
  }]);
  const stop = new AbortController();
  const first = fog.hosts.get(5, { signal: stop.signal });
  const second = fog.hosts.get(5);
  await server.received(1);
  stop.abort();
  await assert.rejects(first, { name: 'AbortError' });
  release();
  await second;
  assert.equal(asked(server), 1);
  assert.deepEqual(bearer(server), ['at-1']);
});

test('CR-7 the token request is retried on 429, 503 and a lost connection', async (t) => {
  for (const [failure, waits] of [
    [() => problem(429, 'rate_limit.exceeded', { 'retry-after': '2' }), [2000]],
    [down, [500]],
    [drop, [500]],
  ]) {
    const { server, clock, fog } = await oauth(t, [failure, token('at-1', 3600)]);
    await fog.hosts.get(5);
    assert.equal(asked(server), 2);
    assert.deepEqual(clock.sleeps, waits);
  }
  const { server, fog } = await oauth(t, [down]);
  await assert.rejects(fog.hosts.get(5), { name: 'FogServerError' });
  assert.equal(asked(server), 3);
});

test('CR-7 invalid_client and rate_limit.auth_failures are never retried, whatever the status', async (t) => {
  for (const refusal of [
    { ...badClient, status: 503 }, () => problem(429, 'rate_limit.auth_failures', { 'retry-after': '1' }),
  ]) {
    const { server, fog } = await oauth(t, [refusal]);
    await assert.rejects(fog.hosts.get(5), FogError);
    assert.equal(asked(server), 1);
  }
});

test('PG-2 a cursor the server repeats raises and does not loop', { timeout: 10_000 }, async (t) => {
  const server = await stub(t, page([{ id: 1 }], 'c2'), page([{ id: 2 }], 'c2'));
  await assert.rejects(all(client(server).hosts.list()), (error) => error instanceof FogError && /cursor/.test(error.message));
  assert.equal(server.requests.length, 2);
});

test('PG-5 a filter value that cannot be sent raises and nothing is sent', async (t) => {
  const server = await stub(t, page([]));
  const fog = client(server);
  const bad = [
    ['a'], new Date(0), null, {}, NaN, Infinity, undefined, () => 1, 1n, new Map(),
    { gt: null }, { gt: undefined }, { gt: {} }, { in: [1] }, { gt: new Date(0) },
  ];
  for (const [index, value] of bad.entries()) {
    const query = { filter: { name: value } };
    const label = `value ${index}`;
    for (const act of [
      async () => all(fog.hosts.list(query)),
      async () => all(fog.resource('/ext/widgets').list(query)),
      () => fog.request('GET', '/ext/widgets', { query }),
    ]) await assert.rejects(act(), FogError, label);
  }
  for (const query of [
    { filter: 'name' }, { filter: ['a'] }, { filter: null }, { 'filter[name]': null }, { limit: NaN },
    { sort: [{}] }, { other: new Date(0) }, { filter: { 'a][like': 'x' } }, new URLSearchParams('a=1'),
  ]) {
    await assert.rejects(fog.request('GET', '/ext/widgets', { query }), FogError);
  }
  assert.equal(server.requests.length, 0);
  // An empty filter and an undefined parameter send nothing.
  await fog.request('GET', '/x', { query: { filter: {}, sort: [], limit: undefined } });
  assert.equal(server.requests[0].url, '/fog/api/v2/x');
});

const KEY = (request) => request.headers['idempotency-key'];
const caught = (promise) => promise.then(() => assert.fail('no error'), (error) => error);

test('ER-2 every FogError from a POST carries the idempotency key that was sent', async (t) => {
  for (const answer of [
    () => problem(422, 'validation.invalid'), drop, () => ({ status: 201, headers: {}, body: '<html>' }),
    () => ({ status: 302, headers: { location: '/x' }, body: '' }),
  ]) {
    const server = await stub(t, answer);
    const error = await caught(client(server).hosts.create({ name: 'a' }));
    assert.ok(error instanceof FogError);
    assert.ok(KEY(server.requests[0]));
    assert.equal(error.idempotencyKey, KEY(server.requests[0]), error.message);
  }
  const server = await stub(t, () => problem(422, 'validation.invalid'));
  assert.equal((await caught(client(server).hosts.create({}, { idempotencyKey: false }))).idempotencyKey, undefined);
  assert.equal((await caught(client(server).hosts.get(5))).idempotencyKey, undefined);
});

test('ER-2 a shared token error carries each POST\'s own key', async (t) => {
  const { fog } = await oauth(t, [badClient]);
  const errors = await Promise.all(['k1', 'k2'].map((idempotencyKey) =>
    caught(fog.hosts.create({ name: 'a' }, { idempotencyKey }))));
  assert.ok(errors.every((error) => error instanceof FogAuthenticationError && error.stack));
  assert.deepEqual(errors.map((error) => error.idempotencyKey), ['k1', 'k2']);
});

test('CL-11 a token the server echoes is removed from the error', async (t) => {
  // The second spelling is how PHP writes a slash in JSON.
  for (const spelled of ['fog_ab/cd', 'fog_ab\\/cd']) {
    const server = await stub(t, {
      status: 400,
      headers: { 'content-type': 'application/problem+json', 'x-echo': 'Bearer fog_ab/cd' },
      body: `{"code":"request.invalid","title":"t","detail":"got ${spelled}"}`,
    });
    const error = await caught(client(server, { credential: { getToken: async () => 'fog_ab/cd' } }).hosts.get(5));
    for (const text of [error.body, error.detail, error.message, error.headers.get('x-echo')]) {
      assert.ok(!/fog_ab/.test(text), text);
      assert.ok(text.includes('[redacted]'), text);
    }
  }
});

test('CL-8 a GET with a body and a Blob in a JSON body raise at once', async (t) => {
  const server = await stub(t, () => json(200, {}));
  const clock = fakeClock();
  const fog = client(server, { clock });
  const blob = new Blob(['x']);
  for (const act of [
    () => fog.request('GET', '/x', { body: { a: 1 } }),
    () => fog.request('get', '/x', { body: null }),
    () => fog.request('POST', '/x', { body: blob }),
    () => fog.hosts.create(blob),
    () => fog.hosts.patch(5, { name: blob }),
    () => fog.request('PUT', '/x', { body: [new Uint8Array(2)] }),
  ]) await assert.rejects(act(), FogError);
  assert.equal(server.requests.length, 0);
  assert.deepEqual(clock.sleeps, []);
});
