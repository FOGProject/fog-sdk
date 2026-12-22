// MIT License
// Copyright (c) 2026 FOG Project
//
// Lost answers, failed refreshes, and input that cannot be sent.

import assert from 'node:assert/strict';
import { test } from 'node:test';
import {
  ClientCredentials, FogAuthenticationError, FogError, FogNotFoundError, FogPreconditionFailedError,
} from '../dist/index.js';
import { client, drop, fakeClock, hang, json, page, problem, stub } from './stub.mjs';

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

test('DT-4 after a lost answer, anything but the sent values raises and change does not run again', async (t) => {
  // The server stored another form, or another writer got in: it cannot be told apart.
  for (const fresh of [host('"v2"', 'A!'), host('"v2"', 'a', 'other'), problem(500, 'server.error')]) {
    const server = await stub(t, host('"v1"'), drop, stale, fresh);
    const { calls, apply } = change();
    const error = await caught(client(server).hosts.modify(5, apply, { preconditionRetries: 3, maxRetries: 1 }));
    assert.ok(error instanceof FogPreconditionFailedError, error.message);
    assert.match(error.message, /may have been saved/);
    assert.deepEqual(calls, ['a']);
    assert.equal(methods(server).filter((m) => m === 'PATCH').length, 2);
  }
});

test('DT-4 after a lost answer, every sent field must read back, not only one', async (t) => {
  const server = await stub(t, host('"v1"'), drop, stale, host('"v2"', 'b', 'lab01'));
  const error = await caught(client(server).hosts.modify(5, () => ({ description: 'b', name: 'new' })));
  assert.ok(error instanceof FogPreconditionFailedError, error.message);
  assert.match(error.message, /may have been saved/);
});

test('DT-4 after a lost answer, a patch with a masked or write-only field raises', async (t) => {
  // hosts.adPass is write-only; settings.value is masked.
  for (const [name, patch] of [['hosts', { adPass: 'x' }], ['settings', { value: 'x' }]]) {
    const server = await stub(t, host('"v1"'), drop, stale, host('"v2"'));
    const error = await caught(client(server)[name].modify(5, () => patch));
    assert.ok(error instanceof FogPreconditionFailedError, error.message);
    assert.match(error.message, /may have been saved/);
    assert.deepEqual(methods(server), ['GET', 'PATCH', 'PATCH']);
  }
});

test('DT-4 with no lost answer, a 412 is never compared', async (t) => {
  const server = await stub(t, host('"v1"'), stale, host('"v2"', 'a!'));
  const { apply } = change();
  const error = await caught(client(server).hosts.modify(5, apply));
  assert.ok(error instanceof FogPreconditionFailedError);
  assert.doesNotMatch(error.message, /may have been saved/);
  assert.deepEqual(methods(server), ['GET', 'PATCH']);
});

test('DT-4 an empty patch sends nothing and returns the object', async (t) => {
  for (const patch of [{}, { name: undefined }]) {
    const server = await stub(t, host('"v1"'));
    const found = await client(server).hosts.modify(5, () => patch);
    assert.deepEqual([found.etag, found.data.name, methods(server)], ['"v1"', 'lab01', ['GET']]);
  }
});

test('DT-5 a field that is not writable raises, it is not dropped', async (t) => {
  for (const patch of [(h) => h, () => ({ name: 'b', nmae: 'c' }), () => undefined, () => [1]]) {
    const server = await stub(t, host('"v1"'));
    await assert.rejects(client(server).hosts.modify(5, patch), FogError);
    assert.deepEqual(methods(server), ['GET']);
  }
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

test('RT-1 a lost DELETE counts a 404 as deleted only when its code says the object is gone', async (t) => {
  for (const other of [
    () => problem(404, 'request.not_found'), () => ({ status: 404, headers: {}, body: '<html>proxy</html>' }),
    () => problem(404, 'host.missing'),
  ]) {
    const server = await stub(t, drop, other);
    await assert.rejects(client(server).hosts.delete(5), FogNotFoundError);
  }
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

test('CR-4 a failed early refresh is one attempt with no wait, and the next one waits 30 s', async (t) => {
  for (const failure of [down, drop, () => problem(429, 'rate_limit.exceeded', { 'retry-after': '60' })]) {
    const { server, clock, fog } = await oauth(t, [token('at-1', 3600), failure]);
    await fog.hosts.get(5);
    clock.time += 3_400_000;
    await fog.hosts.get(5);
    assert.deepEqual([asked(server), clock.sleeps], [2, []]);
    clock.time += 29_999;
    await fog.hosts.get(5);
    assert.equal(asked(server), 2);
    clock.time += 1;
    await fog.hosts.get(5);
    assert.deepEqual([asked(server), clock.sleeps], [3, []]);
    assert.deepEqual(bearer(server), ['at-1', 'at-1', 'at-1', 'at-1']);
  }
});

test('CR-4 with no valid token the full retry rules apply', async (t) => {
  const { server, clock, fog } = await oauth(t, [token('at-1', 3600), down]);
  await fog.hosts.get(5);
  clock.time += 3_600_000;
  await assert.rejects(fog.hosts.get(5), { status: 503 });
  assert.equal(asked(server), 4);
});

test('CR-4 a caller of a failed early refresh whose token has ended gets the full rules', async (t) => {
  let clock;
  const late = () => {
    clock.time += 300_000;
    return down();
  };
  const made = await oauth(t, [token('at-1', 3600), late, down, token('at-2', 3600)]);
  clock = made.clock;
  await made.fog.hosts.get(5);
  clock.time += 3_400_000;
  await made.fog.hosts.get(5);
  assert.deepEqual(bearer(made.server), ['at-1', 'at-2']);
});

test('CR-4 after invalid_client the same error is raised for 30 s without asking', async (t) => {
  const { server, clock, fog } = await oauth(t, [badClient]);
  const first = await caught(fog.hosts.get(5));
  clock.time += 29_999;
  assert.equal(await caught(fog.hosts.get(5)), first);
  assert.equal(asked(server), 1);
  clock.time += 1;
  await caught(fog.hosts.get(5));
  assert.equal(asked(server), 2);
});

test('CR-4 a client refused at the early refresh keeps the held token, then raises the refusal', async (t) => {
  const { server, clock, fog } = await oauth(t, [token('at-1', 3600), badClient]);
  await fog.hosts.get(5);
  clock.time += 3_590_000;
  await fog.hosts.get(5);
  await fog.hosts.get(5);
  assert.equal(asked(server), 2);
  clock.time += 15_000;
  await assert.rejects(fog.hosts.get(5), { code: 'invalid_client' });
  assert.equal(asked(server), 2);
  assert.deepEqual(bearer(server), ['at-1', 'at-1', 'at-1']);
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

test('PG-2 a cursor seen before in this iteration raises', { timeout: 10_000 }, async (t) => {
  const rows = (cursor) => page([{ id: 1 }], cursor);
  const server = await stub(t, rows('c2'), rows('c3'), rows('c2'));
  await assert.rejects(all(client(server).hosts.list()), /cursor/);
  assert.equal(server.requests.length, 3);
  const given = await stub(t, rows('c2'), rows('c1'));
  await assert.rejects(all(client(given).hosts.list({ cursor: 'c1' })), /cursor/);
  assert.equal(given.requests.length, 2);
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
    { 'filter[name]': undefined }, { 'filter[name]': {} }, { 'filter[name]': ['a'] },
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

test('CL-11 the client secret and its Basic value are removed from errors', async (t) => {
  const secret = 'se/cr"et';
  const basic = Buffer.from('id:se%2Fcr%22et').toString('base64');
  // \u0065 is "e": only the parsed text shows the secret.
  const hidden = 's\\u0065\\/cr\\"et';
  const echo = (status) => ({
    status,
    headers: { 'content-type': 'application/problem+json', 'x-echo': `Basic ${basic} ${secret}` },
    body: `{"code":"request.invalid","title":"t","detail":"${hidden} ${basic} se%2Fcr%22et",` +
      `"errors":[{"detail":"${hidden}"}]}`,
  });
  for (const answers of [[echo(400)], [token('at-1', 3600), echo(400)]]) {
    const server = await stub(t, ...answers);
    const fog = client(server, { credential: new ClientCredentials('id', secret), clock: fakeClock() });
    const error = await caught(fog.hosts.get(5));
    const texts = [error.body, error.detail, error.message, error.headers.get('x-echo'), JSON.stringify(error.errors)];
    for (const text of texts) {
      assert.ok(!text.includes(basic) && !/cr(\\*)"|cr%22/.test(text), text);
      assert.ok(text.includes('[redacted]'), text);
    }
  }
});

test('CL-8 %2f, %5c and %00 in a path raise in any case', async (t) => {
  const server = await stub(t, () => json(200, {}));
  const fog = client(server);
  for (const path of ['/x/%2f', '/x/%2F..', '/x%5c', '/x%5C', '/x/%00']) {
    await assert.rejects(fog.request('GET', path), FogError, path);
  }
  assert.equal(server.requests.length, 0);
});

test('CL-8 a binary value, NaN or Infinity anywhere in a JSON body raises', async (t) => {
  const server = await stub(t, () => json(200, {}));
  const fog = client(server);
  for (const value of [Buffer.from('x'), new Uint16Array(1), new ArrayBuffer(1), new Blob(['x']), NaN, -Infinity]) {
    for (const body of [value, { a: [{ b: value }] }]) {
      await assert.rejects(fog.request('POST', '/x', { body }), FogError);
    }
    await assert.rejects(fog.hosts.patch(5, { name: value }), FogError);
  }
  assert.equal(server.requests.length, 0);
});

test('ER-2 a canceled POST carries the idempotency key, before and during the call', async (t) => {
  const server = await stub(t, hang);
  const fog = client(server);
  const before = new AbortController();
  before.abort();
  const early = await caught(fog.hosts.create({}, { signal: before.signal, idempotencyKey: 'k1' }));
  assert.deepEqual([early.name, early.idempotencyKey], ['AbortError', 'k1']);
  const during = new AbortController();
  const calls = ['k2', 'k3'].map((idempotencyKey) =>
    caught(fog.hosts.create({}, { signal: during.signal, idempotencyKey })));
  await server.received(2);
  during.abort();
  assert.deepEqual((await Promise.all(calls)).map((e) => [e.name, e.idempotencyKey]),
    [['AbortError', 'k2'], ['AbortError', 'k3']]);
  const got = await caught(fog.hosts.get(5, { signal: before.signal }));
  assert.equal(got, before.signal.reason);
});

test('ER-2 a POST whose credential fails carries the key too', async (t) => {
  const server = await stub(t, () => json(200, {}));
  const credential = { getToken: () => { throw new TypeError('vault down'); } };
  const error = await caught(client(server, { credential }).hosts.create({}, { idempotencyKey: 'k1' }));
  assert.ok(error instanceof FogError);
  assert.deepEqual([error.idempotencyKey, error.cause.message], ['k1', 'vault down']);
});
