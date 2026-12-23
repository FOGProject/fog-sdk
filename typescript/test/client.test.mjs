// MIT License
// Copyright (c) 2026 FOG Project

import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:https';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import * as tls from 'node:tls';
import { inspect } from 'node:util';
import {
  ClientCredentials, FogClient, FogConnectionError, FogError, FogTimeoutError, StaticToken, VERSION,
} from '../dist/index.js';
import { agentOptions } from '../dist/core/dispatcher.js';
import { rules } from '../dist/generated/rules.js';
import { client, drop, fakeClock, hang, json, problem, stub } from './stub.mjs';

const ok = () => json(200, { id: 5, name: 'lab01' });

test('CL-1 one client holds the settings for every call', async (t) => {
  const server = await stub(t, ok);
  const clock = fakeClock();
  const fog = client(server, { timeout: 12, maxRetries: 0, appId: 'mine/1', clock });
  await fog.hosts.get(5);
  await fog.images.get(5);
  assert.deepEqual(clock.timers.map((timer) => timer.ms), [12_000, 12_000]);
  assert.ok(server.requests.every((r) => r.headers['user-agent'].startsWith('mine/1 ')));
});

test('CL-2 the client adds /api/v2 to the web root and has no default server', async (t) => {
  const server = await stub(t, ok);
  await client({ url: `${server.url}/` }).hosts.get(5);
  assert.equal(server.requests[0].url, '/fog/api/v2/hosts/5');
  delete process.env.FOG_SDK_SERVER;
  assert.throws(() => new FogClient({ credential: new StaticToken('fog_a') }), /No server/);
});

test('CL-3 a base URL that is not https is refused unless allowHttp is set', () => {
  const credential = new StaticToken('fog_a');
  assert.throws(() => new FogClient({ baseUrl: 'http://fog.example.com/fog', credential }), /https/);
  assert.throws(() => new FogClient({ baseUrl: 'ftp://fog.example.com', credential, allowHttp: true }), /https/);
  new FogClient({ baseUrl: 'http://fog.example.com/fog', credential, allowHttp: true });
  new FogClient({ baseUrl: 'https://fog.example.com/fog', credential });
  // A "?" or "#" with nothing after it parses to an empty query or fragment.
  for (const baseUrl of ['https://fog.example.com/fog?', 'https://fog.example.com/fog#']) {
    assert.throws(() => new FogClient({ baseUrl, credential }), /query or a fragment/, baseUrl);
  }
});

test('CL-4 FOG_SDK_SERVER and FOG_SDK_TOKEN fill a missing server and token', async (t) => {
  const server = await stub(t, ok);
  process.env.FOG_SDK_SERVER = server.url;
  process.env.FOG_SDK_TOKEN = 'fog_from_env';
  t.after(() => {
    delete process.env.FOG_SDK_SERVER;
    delete process.env.FOG_SDK_TOKEN;
  });
  await new FogClient({ allowHttp: true }).hosts.get(5);
  assert.equal(server.requests[0].headers.authorization, 'Bearer fog_from_env');
});

test('CL-5 the default timeout is 60 s and the connect timeout 10 s', async (t) => {
  const server = await stub(t, ok);
  const clock = fakeClock();
  await client(server, { clock }).hosts.get(5);
  assert.equal(clock.timers[0].ms, 60_000);
  const none = { headersTimeout: 0, bodyTimeout: 0 };
  assert.deepEqual(agentOptions({}), { ...none, connect: { timeout: 10_000 } });
  assert.deepEqual(agentOptions({ connectTimeout: 2.5 }), { ...none, connect: { timeout: 2500 } });
});

test('CL-5 the real timer ends an attempt that hangs', { timeout: 10_000 }, async (t) => {
  const server = await stub(t, hang);
  const fog = new FogClient({ baseUrl: server.url, allowHttp: true, credential: new StaticToken('fog_a'),
    timeout: 0.05, maxRetries: 0 });
  await assert.rejects(fog.hosts.get(5), { name: 'FogTimeoutError' });
});

test('CL-5 a number that is NaN, negative or infinite is refused', async (t) => {
  const server = await stub(t, ok);
  for (const bad of [NaN, -1, Infinity]) {
    for (const name of ['timeout', 'connectTimeout', 'maxRetries']) {
      assert.throws(() => client(server, { [name]: bad }), FogError, `${name} ${bad}`);
    }
    for (const name of ['timeout', 'maxRetries']) {
      await assert.rejects(client(server).hosts.get(5, { [name]: bad }), FogError, `call ${name} ${bad}`);
    }
  }
  assert.equal(server.requests.length, 0);
});

test('CL-5 a timeout is above 0 and at most 2147483 s, and maxRetries is a whole number', async (t) => {
  const server = await stub(t, ok);
  for (const [name, bad] of [['timeout', 0], ['connectTimeout', 0], ['timeout', 2147483.5],
    ['connectTimeout', 2147484], ['maxRetries', 1.5]]) {
    assert.throws(() => client(server, { [name]: bad }), FogError, `${name} ${bad}`);
    if (name !== 'connectTimeout') await assert.rejects(client(server).hosts.get(5, { [name]: bad }), FogError);
  }
  assert.equal(server.requests.length, 0);
  client(server, { timeout: 2147483, connectTimeout: 0.001, maxRetries: 0 });
});

// Without undici the built-in fetch connects with its own 10 s, so the stated default must be it.
test('CL-5 the default connect timeout is the built-in one, 10 s', () => {
  assert.equal(rules.defaults.connectTimeoutSeconds, 10);
});

test('CL-5 a connect timeout goes through undici and requests still work', async (t) => {
  const server = await stub(t, ok);
  const found = await client(server, { connectTimeout: 5 }).hosts.get(5);
  assert.equal(found.data.id, 5);
});

test('CL-5 an attempt that passes its timeout raises FogTimeoutError', async (t) => {
  const server = await stub(t, hang);
  const clock = fakeClock();
  const call = client(server, { clock, maxRetries: 0 }).hosts.get(5);
  await server.received(1);
  clock.timers[0].fire();
  await assert.rejects(call, (error) => error instanceof FogTimeoutError && error instanceof FogConnectionError);
});

test('CL-6 a call overrides the timeout, the retries and the headers', async (t) => {
  const server = await stub(t, () => problem(503, 'server.unavailable'));
  const clock = fakeClock();
  await assert.rejects(client(server, { clock }).hosts.get(5, { timeout: 7, maxRetries: 0, headers: { 'x-a': 'b' } }));
  assert.equal(server.requests.length, 1);
  assert.equal(clock.timers[0].ms, 7000);
  assert.equal(server.requests[0].headers['x-a'], 'b');
});

// The real clock: a wait that ignores the signal would take 100 s.
test('CL-6 an AbortSignal ends the wait before a retry', { timeout: 10_000 }, async (t) => {
  const server = await stub(t, () => problem(503, 'server.busy', { 'retry-after': '100' }));
  const fog = new FogClient({ baseUrl: server.url, allowHttp: true, credential: new StaticToken('fog_a') });
  const stop = new AbortController();
  const call = fog.hosts.get(5, { signal: stop.signal });
  await server.received(1);
  setTimeout(() => stop.abort(), 100);
  await assert.rejects(call, { name: 'AbortError' });
  assert.equal(server.requests.length, 1);
});

test('CL-6 an AbortSignal ends the wait for a token', { timeout: 10_000 }, async (t) => {
  const server = await stub(t, ok);
  let release;
  const credential = { getToken: () => new Promise((resolve) => { release = resolve; }) };
  const stop = new AbortController();
  const call = client(server, { credential }).hosts.get(5, { signal: stop.signal });
  setTimeout(() => stop.abort(), 20);
  await assert.rejects(call, { name: 'AbortError' });
  release('fog_late');
  assert.equal(server.requests.length, 0);
});

test('CL-6 an AbortSignal cancels a call, and it is not retried', async (t) => {
  const server = await stub(t, hang);
  const stop = new AbortController();
  const call = client(server).hosts.get(5, { signal: stop.signal });
  await server.received(1);
  stop.abort();
  await assert.rejects(call, { name: 'AbortError' });
  assert.equal(server.requests.length, 1);
});

test('CL-7 User-Agent names the app, the SDK, the runtime and the system', async (t) => {
  const server = await stub(t, ok);
  await client(server, { appId: 'fog-mcp/2' }).hosts.get(5);
  assert.equal(
    server.requests[0].headers['user-agent'],
    `fog-mcp/2 fog-sdk-typescript/${VERSION} node/${process.versions.node} (${process.platform} ${process.arch})`);
});

test('CL-8 request() reaches any path with the same credential, retries and errors', async (t) => {
  const server = await stub(t, () => problem(503, 'server.unavailable'), () => json(200, { ok: true }),
    () => problem(404, 'route.not_found'));
  const fog = client(server);
  const found = await fog.request('GET', '/ext/widgets', { query: { filter: { name: 'x' } } });
  assert.deepEqual(found.data, { ok: true });
  assert.equal(server.requests.length, 2);
  assert.equal(server.requests[0].url, '/fog/api/v2/ext/widgets?filter%5Bname%5D=x');
  assert.equal(server.requests[1].headers.authorization, 'Bearer fog_test');
  await assert.rejects(fog.request('GET', '/nope'), { name: 'FogNotFoundError' });
  const before = server.requests.length;
  for (const path of ['//evil.example', 'https://evil.example/', '/a?b=1', '/a#b']) {
    await assert.rejects(fog.request('GET', path), FogError, path);
  }
  assert.equal(server.requests.length, before);
});

test('CL-8 a path that leaves /api/v2/ once parsed is refused', async (t) => {
  const server = await stub(t, ok);
  const fog = client(server);
  for (const path of [
    '/../v1/hosts', '/a/../../x', '/%2e%2e/x', '/a/%2E%2E/%2e%2e/x', '/.%2e/x', '/..', '/a/.\t./..\t/x',
    '/a\n/b', '/a\u0000', '/a\u007f', '/..\\x', '/a\\..\\..\\x',
  ]) {
    await assert.rejects(fog.request('GET', path), FogError, JSON.stringify(path));
    await assert.rejects(fog.resource(path).get(1), FogError, JSON.stringify(path));
  }
  assert.equal(server.requests.length, 0);
  // Dots that stay inside are only odd.
  await fog.request('GET', '/a/%2e%2e/x');
  assert.equal(server.requests[0].url, '/fog/api/v2/x');
});

test('CL-8 a caller\'s Authorization header never replaces the credential', async (t) => {
  const server = await stub(t, ok);
  const fog = client(server);
  await fog.hosts.get(5, { headers: { Authorization: 'Bearer other' } });
  await fog.hosts.create({ name: 'a' }, { headers: { authorization: 'Basic eDp5' } });
  await fog.request('GET', '/x', { headers: { AUTHORIZATION: 'Bearer other' } });
  assert.deepEqual(server.requests.map((r) => r.headers.authorization), Array(3).fill('Bearer fog_test'));
});

test('CL-8 resource() gives the same methods for a path with no types', async (t) => {
  const server = await stub(t, () => json(201, { id: 1 }), () => json(200, { id: 1 }));
  const widgets = client(server).resource('/ext/widgets');
  await widgets.create({ name: 'w' });
  await widgets.get(1);
  assert.deepEqual(server.requests.map((r) => `${r.method} ${r.url}`),
    ['POST /fog/api/v2/ext/widgets', 'GET /fog/api/v2/ext/widgets/1']);
});

test('CL-9 a redirect is not followed and raises FogConnectionError', async (t) => {
  const other = await stub(t, ok);
  const server = await stub(t, { status: 302, headers: { location: `${other.url}/steal` }, body: '' });
  await assert.rejects(client(server).hosts.get(5), (error) =>
    error instanceof FogConnectionError && /redirect/.test(error.message));
  assert.equal(other.requests.length, 0);
  assert.equal(server.requests.length, 1);
});

test('CL-9 the token endpoint does not follow a redirect either', async (t) => {
  const other = await stub(t, ok);
  const server = await stub(t, { status: 307, headers: { location: `${other.url}/token` }, body: '' });
  const fog = client(server, { credential: new ClientCredentials('id', 'secret') });
  await assert.rejects(fog.hosts.get(5), FogConnectionError);
  assert.equal(other.requests.length, 0);
});

test('CL-10 a custom CA adds to the trust', async (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'fog-sdk-ca-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const run = (...args) => execFileSync('openssl', args, { cwd: dir, stdio: 'pipe' });
  run('req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '2', '-subj', '/CN=Test CA',
    '-keyout', 'ca.key', '-out', 'ca.pem');
  run('req', '-newkey', 'rsa:2048', '-nodes', '-subj', '/CN=127.0.0.1', '-keyout', 'srv.key', '-out', 'srv.csr');
  writeFileSync(join(dir, 'ext'), 'subjectAltName=IP:127.0.0.1\nbasicConstraints=CA:FALSE\n');
  run('x509', '-req', '-in', 'srv.csr', '-CA', 'ca.pem', '-CAkey', 'ca.key', '-CAcreateserial',
    '-days', '2', '-extfile', 'ext', '-out', 'srv.pem');
  const read = (name) => readFileSync(join(dir, name), 'utf8');
  const server = createServer({ key: read('srv.key'), cert: read('srv.pem') }, (request, response) => {
    response.writeHead(200, { 'content-type': 'application/json' });
    response.end('{"id":5}');
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  t.after(() => {
    server.closeAllConnections();
    server.close();
  });
  const options = {
    baseUrl: `https://127.0.0.1:${server.address().port}/fog`,
    credential: new StaticToken('fog_a'),
    maxRetries: 0,
  };
  await assert.rejects(new FogClient(options).hosts.get(5), FogConnectionError);
  // There is no option to skip verification.
  await assert.rejects(new FogClient({ ...options, rejectUnauthorized: false }).hosts.get(5), FogConnectionError);
  assert.equal((await new FogClient({ ...options, ca: read('ca.pem') }).hosts.get(5)).data.id, 5);
  const trust = agentOptions({ ca: read('ca.pem') }).connect.ca;
  const usual = tls.getCACertificates?.('default') ?? tls.rootCertificates;
  assert.ok(usual.length > 1);
  assert.deepEqual(trust, [...usual, read('ca.pem')]);
});

test('CL-11 the client, the credentials and the errors never show a credential', async (t) => {
  const secret = 'fog_VERYSECRET';
  const server = await stub(t, () => problem(401, 'auth.unauthenticated'), drop);
  const fog = client(server, { credential: new StaticToken(secret), maxRetries: 0 });
  const shown = (value) => `${inspect(value, { depth: 8, showHidden: true })} ${JSON.stringify(value) ?? ''}`;
  const errors = [];
  for (let i = 0; i < 2; i += 1) await fog.hosts.get(5).catch((error) => errors.push(error));
  await client(server, { credential: new StaticToken(`${secret}\nx`) }).hosts.get(5)
    .catch((error) => errors.push(error));
  await client(server).hosts.get(5, { headers: { authorization: `${secret}\nx` } })
    .catch((error) => errors.push(error));
  assert.equal(errors.length, 4);
  for (const value of [fog, fog.hosts, new StaticToken(secret), new ClientCredentials('id', secret), ...errors]) {
    assert.ok(!shown(value).includes('VERYSECRET'), shown(value));
    assert.ok(!String(value?.stack).includes('VERYSECRET'));
  }
});
