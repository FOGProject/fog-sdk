// MIT License
// Copyright (c) 2026 FOG Project
//
// Answers that are broken or hostile, and waits.

import assert from 'node:assert/strict';
import { createServer } from 'node:net';
import { test } from 'node:test';
import { inspect } from 'node:util';
import {
  ClientCredentials, FogApiError, FogClient, FogConnectionError, FogError, FogNotFoundError, FogServerError,
  FogTimeoutError, StaticToken,
} from '../dist/index.js';
import { client, fakeClock, json, problem, stub } from './stub.mjs';

const caught = (promise) => promise.then(() => assert.fail('no error'), (error) => error);
const shown = (error) => `${inspect(error, { depth: 10, showHidden: true })}\n${error.stack}\n${error.cause?.stack}`;

// A server that answers bytes which are no HTTP. `answer` gets the Authorization it was sent.
async function raw(t, answer) {
  const server = createServer((socket) => {
    let head = '';
    socket.on('error', () => {});
    socket.on('data', (chunk) => {
      head += chunk.toString('latin1');
      if (!head.includes('\r\n\r\n')) return;
      socket.end(answer(/^authorization: (.*?)\r$/im.exec(head)?.[1] ?? '', head));
      head = '';
    });
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  t.after(() => server.close());
  return { url: `http://127.0.0.1:${server.address().port}/fog` };
}

const broken = {
  header: (sent) => `HTTP/1.1 200 OK\r\nbad header ${sent}\r\n\r\n`,
  status: (sent) => `${sent} nope\r\n\r\n`,
  chunk: (sent) => `HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n${sent}\r\n{"secret":"whsec_ONETIME"}\r\n`,
};

for (const [kind, answer] of Object.entries(broken)) {
  test(`CL-11 an answer with a broken ${kind} puts no credential in the error or its cause`, async (t) => {
    const server = await raw(t, answer);
    const basic = Buffer.from('probe-id:probe-secret-XYZ').toString('base64');
    for (const credential of [new StaticToken('fog_PROBEtok'), new ClientCredentials('probe-id', 'probe-secret-XYZ')]) {
      const fog = client(server, { credential, maxRetries: 0 });
      // Started one at a time: a promise that fails before its turn has no handler yet.
      for (const call of [() => fog.hosts.get(1), () => fog.webhooks.create({ name: 'a', url: 'https://example.com/' })]) {
        const error = await caught(call());
        assert.ok(error instanceof FogError, String(error));
        for (const secret of ['fog_PROBEtok', 'probe-secret-XYZ', basic, 'whsec_ONETIME']) {
          assert.ok(!shown(error).includes(secret), `${secret} is shown:\n${shown(error)}`);
        }
        // The transport's own object is not handed on: it holds the bytes, as
        // `data`, on a cause of its own cause.
        for (let cause = error.cause; cause; cause = cause.cause) {
          assert.ok(!('data' in cause), 'a cause holds the bytes of the answer');
          assert.equal(cause.cause, undefined);
        }
      }
    }
  });
}

test('CL-11 a very long token is redacted, and a 503 with it is retried', async (t) => {
  const token = `fog_${'ab/cd'.repeat(2150)}`;
  const server = await stub(t, (seen) => problem(503, 'server.busy', {}, { detail: `saw ${seen.headers.authorization}` }));
  const error = await caught(client(server, { credential: new StaticToken(token) }).hosts.get(1));
  assert.ok(error instanceof FogServerError, String(error));
  assert.equal(server.requests.length, 3);
  assert.equal(error.detail, 'saw Bearer [redacted]');
  assert.ok(!shown(error).includes(token.slice(0, 40)));
});

test('CL-11 every spelling of a secret is redacted', async (t) => {
  const token = 'fog_a/b\\c"d%e';
  const units = [...token].map((c) => `\\u${c.charCodeAt(0).toString(16).padStart(4, '0').toUpperCase()}`).join('');
  const percent = [...token].map((c) => `%${c.charCodeAt(0).toString(16).padStart(2, '0')}`).join('');
  const server = await stub(t, { status: 500, headers: {},
    body: [token, JSON.stringify(token), token.replaceAll('/', '\\/'), units, percent].join(' | ') });
  const error = await caught(client(server, { credential: new StaticToken(token) }).hosts.get(1));
  assert.equal(error.body, '[redacted] | "[redacted]" | [redacted] | [redacted] | [redacted]');
});

test('ER-7 a header with other bytes than ASCII does not hide the status', async (t) => {
  const server = await stub(t, problem(404, 'resource.not_found', { via: '1.1 pr\u00f6xy' }));
  const error = await caught(client(server).hosts.get(1));
  assert.ok(error instanceof FogNotFoundError, String(error));
  assert.equal(server.requests.length, 1);
});

for (const location of ['http://[zz]/', 'http://999.999.999.999/', 'http://xn--a/', `https://${'a'.repeat(9000)}`]) {
  test(`ER-7 a redirect to ${location.slice(0, 30)} is one request and a refused redirect`, async (t) => {
    const server = await stub(t, { status: 307, headers: { location }, body: '' });
    const error = await caught(client(server).hosts.create({ name: 'a' }));
    assert.ok(error instanceof FogConnectionError, String(error));
    assert.match(error.message, /307, a redirect/);
    assert.equal(server.requests.length, 1);
  });
}

const badGzip = (status) => ({ status, headers: { 'content-encoding': 'gzip' }, body: '<html>not gzip</html>' });

test('ER-7 a body that cannot be decoded keeps the status, and is not retried', async (t) => {
  for (const [status, type] of [[500, FogServerError], [403, FogApiError], [200, FogApiError]]) {
    const server = await stub(t, badGzip(status));
    const error = await caught(client(server).hosts.create({ name: 'a' }));
    assert.ok(error instanceof type, `${status}: ${error}`);
    assert.equal(error.status, status);
    assert.equal(server.requests.length, 1);
    assert.ok(error.idempotencyKey);
  }
});

for (const [what, call] of [
  ['patch with ifMatch ""', (fog) => fog.hosts.patch(1, {}, { ifMatch: '' })],
  ['delete with a blank ifMatch', (fog) => fog.hosts.delete(1, { ifMatch: '  ' })],
  ['get with ifNoneMatch ""', (fog) => fog.hosts.get(1, { ifNoneMatch: '' })],
  ['a blank If-Match header', (fog) => fog.request('DELETE', '/hosts/1', { headers: { 'If-Match': ' ' } })],
]) {
  test(`DT-3 ${what} raises, and nothing is sent`, async (t) => {
    const server = await stub(t, json(200, {}));
    const error = await caught(call(client(server)));
    assert.match(error.message, /is empty/);
    assert.equal(server.requests.length, 0);
  });
}

test('CR-4 during an early refresh, a caller with a valid token does not wait', { timeout: 10_000 }, async (t) => {
  let release;
  const gate = new Promise((resolve) => { release = resolve; });
  let tokens = 0;
  const server = await stub(t, async (seen) => {
    if (!seen.url.endsWith('/oauth/token')) return json(200, { id: 1 });
    tokens += 1;
    if (tokens > 1) await gate;
    return json(200, { access_token: `t${tokens}`, expires_in: 100 });
  });
  const clock = fakeClock();
  const fog = client(server, { clock, credential: new ClientCredentials('id', 'secret') });
  await fog.hosts.get(1);
  clock.time += 60_000;
  let refreshed = false;
  const starter = fog.hosts.get(1).then(() => { refreshed = true; });
  await server.received(3);
  await Promise.all([fog.hosts.get(1), fog.hosts.get(1)]);
  assert.equal(refreshed, false);
  release();
  await starter;
  assert.deepEqual(server.requests.filter((r) => !r.url.endsWith('/token')).map((r) => r.headers.authorization),
    ['Bearer t1', 'Bearer t1', 'Bearer t1', 'Bearer t2']);
});

// Puts `answer` in the place of the built-in fetch.
const builtIn = (t, answer) => {
  const real = globalThis.fetch;
  globalThis.fetch = answer;
  t.after(() => { globalThis.fetch = real; });
};

test('CL-5 a timeout above 300 s does not use the built-in fetch, which ends at 300 s', async (t) => {
  const server = await stub(t, json(200, { id: 1 }));
  builtIn(t, () => Promise.reject(new Error('the built-in fetch')));
  const fog = new FogClient({ baseUrl: server.url, allowHttp: true, credential: new StaticToken('fog_a'),
    maxRetries: 0 });
  await fog.hosts.get(1, { timeout: 301 });
  await assert.rejects(fog.hosts.get(1, { timeout: 300 }), { name: 'FogConnectionError' });
});

for (const code of ['UND_ERR_HEADERS_TIMEOUT', 'UND_ERR_BODY_TIMEOUT']) {
  test(`CL-5 ${code} is a FogTimeoutError`, async (t) => {
    builtIn(t, () => Promise.reject(new TypeError('fetch failed', { cause: Object.assign(new Error('late'), { code }) })));
    const fog = client({ url: 'http://127.0.0.1:9/fog' }, { maxRetries: 0 });
    const error = await caught(fog.hosts.get(1));
    assert.ok(error instanceof FogTimeoutError, String(error));
  });
}

// A server whose answers stop early: a short Content-Length, or a bad chunk.
// `answers` are [status line, partial body]; the last one repeats.
const short = (status, part) => `HTTP/1.1 ${status} X\r\nContent-Length: 500\r\nConnection: close\r\n\r\n${part}`;
const badChunk = (status, part) =>
  `HTTP/1.1 ${status} X\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n` +
  `${part.length.toString(16)}\r\n${part}\r\nzz\r\n`;

async function cutting(t, ...answers) {
  const requests = [];
  const server = createServer((socket) => {
    socket.on('error', () => {});
    socket.once('data', (chunk) => {
      requests.push(chunk.toString('latin1'));
      socket.end(answers[Math.min(requests.length, answers.length) - 1]);
    });
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  t.after(() => server.close());
  return { url: `http://127.0.0.1:${server.address().port}/fog`, requests };
}

for (const [name, cut] of [['a short Content-Length', short], ['a bad chunk', badChunk]]) {
  test(`ER-7 an error body cut off by ${name} keeps the status`, async (t) => {
    for (const [status, Class, sent] of [[500, FogServerError, 1], [403, FogApiError, 1], [503, FogServerError, 3]]) {
      const server = await cutting(t, cut(status, '{"code":"server.broken"'));
      const error = await caught(client(server).hosts.create({ name: 'a' }));
      assert.ok(error instanceof Class, String(error));
      assert.deepEqual([error.status, error.code, error.body], [status, '', '{"code":"server.broken"']);
      assert.equal(server.requests.length, sent);
      assert.ok(error.idempotencyKey);
    }
  });

  test(`ER-7 a delete with ${name} on its 500 does not report success`, async (t) => {
    const server = await cutting(t, cut(500, 'x'), short(404, ''));
    const error = await caught(client(server).hosts.delete(1));
    assert.ok(error instanceof FogServerError, String(error));
    assert.equal(server.requests.length, 1);
  });

  test(`ER-7 a token answer cut off by ${name} keeps the status`, async (t) => {
    const server = await cutting(t, cut(401, '{"error":"invalid_client"'));
    const fog = client(server, { credential: new ClientCredentials('a', 'b') });
    const error = await caught(fog.hosts.get(1));
    assert.ok(error instanceof FogApiError, String(error));
    assert.deepEqual([error.status, error.code], [401, '']);
    assert.equal(server.requests.length, 1);
  });

  test(`ER-7 a 200 cut off by ${name} is a lost connection, and is retried`, async (t) => {
    const server = await cutting(t, cut(200, '{"id"'));
    const error = await caught(client(server).hosts.get(1));
    assert.ok(error instanceof FogConnectionError, String(error));
    assert.equal(server.requests.length, 3);
  });

  test(`CL-11 the start of a secret at the end of a body cut by ${name} is redacted`, async (t) => {
    const server = await cutting(t, cut(500, 'saw Bearer fog_PROBE'));
    const error = await caught(client(server, { credential: new StaticToken('fog_PROBEtoken') }).hosts.get(1));
    assert.equal(error.body, 'saw Bearer [redacted]');
  });
}

test('ER-7 a redirect with a body that is cut off is one refused redirect', async (t) => {
  const server = await cutting(t, short(302, 'x'));
  const error = await caught(client(server).hosts.get(1));
  assert.match(error.message, /302, a redirect/);
  assert.equal(server.requests.length, 1);
});

for (const [status, Class] of [[500, FogServerError], [200, FogTimeoutError]]) {
  test(`ER-7 a ${status} body that arrives too slowly ends at the timeout`, async (t) => {
    const server = createServer((socket) => {
      socket.on('error', () => {});
      socket.once('data', () => {
        socket.write(`HTTP/1.1 ${status} X\r\nContent-Length: 500\r\n\r\n`);
        const drip = setInterval(() => socket.write('a'), 20);
        socket.on('close', () => clearInterval(drip));
      });
    });
    await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
    t.after(() => server.close());
    const url = `http://127.0.0.1:${server.address().port}/fog`;
    const started = Date.now();
    const error = await caught(client({ url }, { clock: undefined, maxRetries: 0, timeout: 0.3 }).hosts.get(1));
    assert.ok(error instanceof Class, String(error));
    assert.ok(Date.now() - started < 3000);
    if (status === 500) assert.match(error.body, /^a+$/);
  });
}

test('CL-11 a quote that is escaped with a backslash is redacted', async (t) => {
  const server = await stub(t, { status: 500, headers: {}, body: "saw fog_a\\'b\\\\c" });
  const error = await caught(client(server, { credential: new StaticToken("fog_a'b\\c") }).hosts.get(1));
  assert.equal(error.body, 'saw [redacted]');
});

test('DT-3 an ifMatch that is null raises, and nothing is sent', async (t) => {
  const server = await stub(t, json(200, {}));
  const fog = client(server);
  for (const call of [
    () => fog.hosts.patch(5, {}, { ifMatch: null }),
    () => fog.hosts.delete(5, { ifMatch: null }),
    () => fog.hosts.get(5, { ifNoneMatch: null }),
    () => fog.request('DELETE', '/hosts/5', { headers: { 'If-Match': null } }),
  ]) {
    const error = await caught(call());
    assert.match(error.message, /is null/);
  }
  assert.equal(server.requests.length, 0);
  await fog.hosts.delete(5, { ifMatch: undefined });
  assert.equal(server.requests[0].headers['if-match'], undefined);
});

test('DT-3 taskConfirmation is sent as FOG-Task-Confirmation, and a null or blank one raises', async (t) => {
  const server = await stub(t, { status: 204, headers: {}, body: '' });
  const fog = client(server);
  for (const taskConfirmation of [null, '', '  ']) {
    const error = await caught(fog.tasks.cancel(5, { taskConfirmation }));
    assert.match(error.message, /(FOG-Task-Confirmation|fog-task-confirmation) is (null|empty)/);
  }
  assert.equal(server.requests.length, 0);
  await fog.tasks.cancel(5, { taskConfirmation: 'abc123' });
  await fog.tasks.cancel(5);
  assert.deepEqual(server.requests.map((request) => request.headers['fog-task-confirmation']), ['abc123', undefined]);
});

// Existing behavior that stays: an error keeps the raw body.
test('ER-2 the extra members of a task conflict stay in the body of the error', async (t) => {
  const extra = { requestedTask: { typeId: 1 }, conflicts: [{ host: { id: 5 } }], targetHostIds: [5], otherConflicts: true };
  const server = await stub(t, problem(409, 'task.active_conflict', {}, extra));
  const error = await caught(client(server).hosts.startTask(5, { taskTypeId: 1, reportTaskConflicts: true }));
  assert.equal(error.constructor.name, 'FogConflictError');
  assert.equal(error.code, 'task.active_conflict');
  const { requestedTask, conflicts, targetHostIds, otherConflicts } = JSON.parse(error.body);
  assert.deepEqual({ requestedTask, conflicts, targetHostIds, otherConflicts }, extra);
});

for (const [bytes, secret, character] of [[2, 'p\u00e4ssw\u00f6rd-x', '\u00f6'], [4, 'p\u00e4ssw\u{1f511}rd-x', '\u{1f511}']]) {
  test(`CL-11 a secret cut inside a character of ${bytes} bytes is redacted`, async (t) => {
    // Half of the bytes of the character arrive.
    const part = Buffer.concat([Buffer.from(`saw ${secret.slice(0, secret.indexOf(character))}`),
      Buffer.from(character).subarray(0, bytes / 2)]);
    const server = await cutting(t,
      Buffer.concat([Buffer.from('HTTP/1.1 401 X\r\nContent-Length: 500\r\nConnection: close\r\n\r\n'), part]));
    const error = await caught(client(server, { credential: new ClientCredentials('a', secret) }).hosts.get(1));
    assert.equal(error.body, 'saw [redacted]');
  });
}
