// MIT License
// Copyright (c) 2026 FOG Project
//
// Refused tokens, keys, redaction and the values a call may be given.

import assert from 'node:assert/strict';
import { test } from 'node:test';
import { inspect } from 'node:util';
import { ClientCredentials, FogConnectionError, FogError, FogPreconditionFailedError, StaticToken } from '../dist/index.js';
import { client, drop, fakeClock, hang, json, problem, stub } from './stub.mjs';

const caught = (promise) => promise.then(() => assert.fail('no error'), (error) => error);
const isToken = (request) => request.url.endsWith('/oauth/token');
const token = (value) => json(200, { access_token: value, token_type: 'Bearer', expires_in: 3600 });
const badClient = { status: 401, headers: {}, body: '{"error":"invalid_client"}' };
const revoked = () => problem(401, 'auth.token_revoked');

test('CR-6 the client tells the credential the refused token until it gives another, a keyless POST included',
  async (t) => {
    let issued = 0;
    const server = await stub(t, (request) => {
      if (isToken(request)) return token(`at-${++issued}`);
      return request.headers.authorization === 'Bearer at-1' ? revoked() : json(201, { id: 1 });
    });
    const fog = client(server, { credential: new ClientCredentials('id', 'secret') });
    const keyless = () => fog.hosts.create({ name: 'a' }, { idempotencyKey: false });
    await assert.rejects(keyless(), { status: 401 });
    await keyless();
    await keyless();
    assert.equal(issued, 2);

    const told = [];
    const answers = ['one', 'one', 'one', 'one', 'two'];
    const custom = { getToken: async (context) => {
      told.push(context.rejected);
      return answers[told.length - 1];
    } };
    const api = await stub(t, (request) =>
      request.headers.authorization === 'Bearer one' ? revoked() : json(200, { id: 5 }));
    const other = client(api, { credential: custom });
    await assert.rejects(other.hosts.get(5), { status: 401 });
    await assert.rejects(other.hosts.get(5), { status: 401 });
    await other.hosts.get(5);
    assert.deepEqual(told, [undefined, 'one', 'one', 'one', 'one']);
  });

test('CR-4 a refused token is not sent again when its refresh fails', async (t) => {
  let asked = 0;
  const server = await stub(t, (request) => {
    if (isToken(request)) return ++asked === 1 ? token('at-1') : badClient;
    return revoked();
  });
  const fog = client(server, { credential: new ClientCredentials('id', 'secret') });
  for (let i = 0; i < 3; i += 1) await assert.rejects(fog.hosts.get(5), { code: 'invalid_client' });
  assert.equal(server.requests.filter((r) => !isToken(r)).length, 1);
  assert.equal(asked, 2);
});

test('RT-4 a key that is empty, too long or not printable ASCII raises and nothing is sent', async (t) => {
  const server = await stub(t, json(201, { id: 1 }));
  const fog = client(server);
  const bad = ['', '   ', 'a'.repeat(256), 'caf\u00e9', 'a\tb', 'a\n', 5, null];
  for (const key of bad) {
    await assert.rejects(fog.hosts.create({}, { idempotencyKey: key }), FogError, JSON.stringify(key));
    if (typeof key === 'string') {
      await assert.rejects(fog.hosts.create({}, { headers: { 'IDEMPOTENCY-key': key } }), FogError);
    }
  }
  assert.equal(server.requests.length, 0);
  await fog.hosts.create({}, { idempotencyKey: 'a'.repeat(255) });
  await fog.hosts.create({}, { idempotencyKey: false, headers: { 'Idempotency-Key': '' } });
  assert.deepEqual(server.requests.map((r) => r.headers['idempotency-key']), ['a'.repeat(255), undefined]);
});

test('RT-4 the key option wins over the header', async (t) => {
  const server = await stub(t, json(201, { id: 1 }));
  await client(server).hosts.create({}, { idempotencyKey: 'option', headers: { 'Idempotency-Key': 'header' } });
  assert.equal(server.requests[0].headers['idempotency-key'], 'option');
});

// Each text the error shows.
const shown = (error) => [error.message, error.body, error.detail, JSON.stringify(error.errors),
  error.cause?.message ?? '', ...(error.headers ? [...error.headers.values()] : [])].join('\n');

test('CL-11 the token POST redacts what it sent, behind a wrapper too', async (t) => {
  const echo = (request) => ({
    status: 400,
    headers: { 'x-echo': request.headers.authorization },
    body: JSON.stringify({ error: 'invalid_request',
      error_description: `${request.headers.authorization} s3cr3t/value s3cr3t%2fvalue` }),
  });
  const server = await stub(t, echo);
  const inner = new ClientCredentials('id', 's3cr3t/value');
  const wrapper = { getToken: (context) => inner.getToken(context) };
  const error = await caught(client(server, { credential: wrapper }).hosts.get(5));
  const basic = server.requests[0].headers.authorization.slice('Basic '.length);
  assert.ok(!/s3cr3t/.test(shown(error)) && !shown(error).includes(basic), shown(error));
});

test('CL-11 the token POST of a custom credential redacts the password and the form secrets', async (t) => {
  const secrets = ['pa ss+word', 'cs/1', 'rt:2', 'as=3'];
  const basic = Buffer.from('id:pa+ss%2Bword').toString('base64');
  const sent = 'client_secret=cs%2F1&refresh_token=rt%3A2&assertion=as%3D3';
  const echoed = `${basic} pa+ss%2bword pa ss+word ${secrets.join(' ')} cs%2f1 rt%3a2 as%3d3 pa%2Bss`;
  const server = await stub(t, { status: 400, headers: { 'x-echo': echoed }, body: echoed });
  let answer;
  const credential = { getToken: async (context) => {
    answer = await context.post(context.tokenUrl, { Authorization: `Basic ${basic}` }, sent);
    throw answer.error;
  } };
  const error = await caught(client(server, { credential }).hosts.get(5));
  for (const text of [shown(error), answer.text, answer.headers.get('x-echo')]) {
    for (const secret of [basic, ...secrets, 'cs%2f1', 'rt%3a2', 'as%3d3', 'pa+ss%2bword']) {
      assert.ok(!text.includes(secret), `${secret} in ${text}`);
    }
  }
});

test('CL-11 a Basic password that was not form encoded is redacted as it was sent', async (t) => {
  const server = await stub(t, { status: 400, body: 'refused: p%ffss' });
  const Authorization = `Basic ${Buffer.from('id:p%ffss').toString('base64')}`;
  let answer;
  const credential = { getToken: async (context) => {
    answer = await context.post(context.tokenUrl, { Authorization }, 'grant_type=x');
    throw answer.error;
  } };
  await caught(client(server, { credential }).hosts.get(5));
  assert.equal(answer.text, 'refused: [redacted]');
});

test('CL-11 percent encoding is matched in any letter case', async (t) => {
  const server = await stub(t, () => json(400, { code: 'request.invalid', detail: 'x se%2fcr et se%2Fcr%20et' }));
  const credential = new ClientCredentials('id', 'se/cr et');
  const error = await caught(client(server, { credential }).hosts.get(5));
  assert.ok(!/cr( |%20)et/.test(shown(error)), shown(error));
});

test('CL-11 a body that is not JSON, and the names of JSON, are redacted', async (t) => {
  const page = await stub(t, (request) => ({ status: 502, headers: {}, body: `<html>${request.headers.authorization}` }));
  const html = await caught(client(page, { maxRetries: 0 }).hosts.get(5));
  assert.equal(html.body, '<html>Bearer [redacted]');
  // \u0066 is "f": only the parsed name shows the token.
  const named = await stub(t, { status: 400, headers: {}, body: '{"code":"request.invalid","\\u0066og_test":1}' });
  const parsed = await caught(client(named).hosts.get(5));
  const sent = named.requests[0].headers.authorization.slice('Bearer '.length);
  assert.equal(sent, 'fog_test');
  assert.ok(!parsed.body.includes(sent), parsed.body);
});

test('CR-4 a 200 with no access_token raises with status 200 and no body', async (t) => {
  for (const body of [{ token: 'x' }, { access_token: '' }, { access_token: 5 }]) {
    const server = await stub(t, json(200, body));
    const error = await caught(client(server, { credential: new ClientCredentials('id', 's') }).hosts.get(5));
    assert.deepEqual([error.name, error.status, error.body], ['FogApiError', 200, '']);
    assert.equal(server.requests.length, 1);
  }
});

test('CR-4 a 2xx that is not 200 raises with no body: it may hold a token', async (t) => {
  // The second shape is one that CR-7 reads.
  for (const body of [{ access_token: 'hidden' }, { access_token: 'hidden', error: 'hidden' }]) {
    const server = await stub(t, json(201, body));
    const error = await caught(client(server, { credential: new ClientCredentials('id', 's') }).hosts.get(5));
    assert.deepEqual([error.name, error.status, error.body], ['FogApiError', 201, '']);
    assert.ok(!inspect(error).includes('hidden'));
  }
});

const host = (tag) => json(200, { id: 5, name: 'a' }, { etag: tag });

test('DT-4 modify() refuses a caller\'s If-Match or If-None-Match and sends nothing', async (t) => {
  const server = await stub(t, host('"v1"'));
  for (const headers of [{ 'If-Match': '*' }, { 'if-NONE-match': '"x"' }]) {
    await assert.rejects(client(server).hosts.modify(5, () => ({ name: 'b' }), { headers }), FogError);
  }
  assert.equal(server.requests.length, 0);
});

test('DT-3 the ifMatch option wins over the header', async (t) => {
  const server = await stub(t, host('"v1"'));
  const fog = client(server);
  const options = { ifMatch: '"option"', headers: { 'If-Match': '"header"' } };
  await fog.hosts.patch(5, { name: 'b' }, options);
  await fog.hosts.replace(5, { name: 'b' }, options);
  await fog.hosts.delete(5, options);
  await fog.hosts.get(5, { ifNoneMatch: '"option"', headers: { 'if-none-match': '"header"' } });
  assert.deepEqual(server.requests.map((r) => r.headers['if-match'] ?? r.headers['if-none-match']),
    ['"option"', '"option"', '"option"', '"option"']);
});

test('DT-4 a cancel during the read after a lost answer raises the cancel', async (t) => {
  const server = await stub(t, host('"v1"'), drop, problem(412, 'request.precondition_failed'), hang);
  const stop = new AbortController();
  const call = caught(client(server).hosts.modify(5, () => ({ name: 'b' }), { signal: stop.signal }));
  await server.received(4);
  stop.abort();
  const error = await call;
  assert.equal(error.name, 'AbortError');
  assert.ok(!(error instanceof FogPreconditionFailedError));
});

test('DT-4 preconditionRetries that is not a whole number raises and nothing is sent', async (t) => {
  const server = await stub(t, host('"v1"'));
  for (const preconditionRetries of [-1, 1.5, NaN, Infinity, '1']) {
    await assert.rejects(client(server).hosts.modify(5, () => ({}), { preconditionRetries }), FogError);
  }
  assert.equal(server.requests.length, 0);
});

test('DT-7 the data of a named file is a string, bytes or a blob', async (t) => {
  const server = await stub(t, json(200, {}));
  const fog = client(server);
  const upload = (data) => fog.storageGroups.uploadSnapinFiles(1, { snapinFiles: { name: 'a.sh', data } });
  const bytes = Buffer.from('echo a');
  const good = ['echo a', bytes, Buffer.from('xxecho a').subarray(2), Uint8Array.from(bytes).buffer,
    new DataView(Uint8Array.from(bytes).buffer), new Blob(['echo a'])];
  for (const data of good) await upload(data);
  for (const request of server.requests) {
    assert.match(request.text, /filename="a\.sh"\r\n[^\r]*\r\n\r\necho a\r\n/);
  }
  for (const data of [null, undefined, 5, {}, ['a']]) await assert.rejects(upload(data), FogError, String(data));
  await assert.rejects(fog.storageGroups.uploadSnapinFiles(1, { snapinFiles: { name: 'a.sh' } }), FogError);
  assert.equal(server.requests.length, good.length);
});

test('DT-7 a bare value that is no file, text, number or boolean raises and nothing is sent', async (t) => {
  const server = await stub(t, json(200, {}));
  const fog = client(server);
  const upload = (value) => fog.storageGroups.uploadSnapinFiles(1, { snapinFiles: value });
  for (const value of [{ data: 'a' }, { name: '', data: 'a' }, null, Buffer.from('a'), new ArrayBuffer(1), {}, NaN, 5n, () => 1, ['a', null]]) {
    await assert.rejects(upload(value), FogError, String(value));
  }
  assert.equal(server.requests.length, 0);
});

test('CR-6 a credential hears of the refused token until it gives another', async (t) => {
  const expired = json(401, { code: 'auth.token_revoked' });
  const server = await stub(t, expired, json(200, {}));
  const told = [];
  const credential = {
    getToken: async ({ rejected }) => {
      told.push(rejected);
      return rejected === undefined && told.length === 1 ? 'old' : 'new';
    },
  };
  const fog = client(server, { credential });
  await fog.hosts.get(5);
  await fog.hosts.get(5);
  assert.deepEqual(told, [undefined, 'old', undefined]);
});

test('CR-1 a token or a client id or secret that is missing raises when the credential is made', () => {
  for (const value of [undefined, null, '', 5]) {
    assert.throws(() => new StaticToken(value), FogError, `token ${value}`);
    assert.throws(() => new ClientCredentials(value, 's'), FogError, `id ${value}`);
    assert.throws(() => new ClientCredentials('id', value), FogError, `secret ${value}`);
  }
});

test('CR-1 a credential that gives a token that is not a string raises and nothing is sent', async (t) => {
  const server = await stub(t, json(200, {}));
  for (const value of [undefined, null, '', 5]) {
    const credential = { getToken: async () => value };
    await assert.rejects(client(server, { credential }).hosts.get(5), FogError, String(value));
  }
  assert.equal(server.requests.length, 0);
});

test('CL-8 a body that cannot be JSON, or a method that is no HTTP token, raises FogError', async (t) => {
  const server = await stub(t, json(200, {}));
  const fog = client(server);
  const cycle = {};
  cycle.self = cycle;
  for (const body of [cycle, 1n, () => 1, new Set([1]), { a: new Map() }, [Symbol('s')], { a: /x/ },
    { toJSON: () => { throw new Error('no'); } }]) {
    await assert.rejects(fog.request('POST', '/x', { body }), FogError);
  }
  for (const method of ['PO ST', '', undefined, 'GET\r\n', 'a/b']) {
    await assert.rejects(fog.request(method, '/x'), FogError, String(method));
  }
  assert.equal(server.requests.length, 0);
  class Named { name = 'a'; }
  await fog.request('POST', '/x', { body: { when: new Date(0), gone: undefined, one: new Named() } });
  assert.equal(server.requests[0].text, '{"when":"1970-01-01T00:00:00.000Z","one":{"name":"a"}}');
});

test('CL-8 a HEAD with a body raises and nothing is sent', async (t) => {
  const server = await stub(t, json(200, {}));
  await assert.rejects(client(server).request('HEAD', '/x', { body: {} }), (error) =>
    error instanceof FogError && !(error instanceof FogConnectionError));
  assert.equal(server.requests.length, 0);
});

test('PG-5 an operator name that holds a bracket raises', async (t) => {
  const server = await stub(t, json(200, {}));
  for (const test_ of [{ 'gt][x': 5 }, { 'g[t': 5 }]) {
    await assert.rejects(client(server).request('GET', '/x', { query: { filter: { id: test_ } } }), FogError);
  }
  assert.equal(server.requests.length, 0);
});

test('PG-5 a filter written as one key has the form filter[name] or filter[name][op]', async (t) => {
  const server = await stub(t, json(200, { data: [], page: { total: 0, nextCursor: null, prevCursor: null } }));
  const fog = client(server);
  for (const key of ['filter[id][gt][x]', 'filter[a]b]', 'filter[]', 'filter[a', 'filter[a]x']) {
    await assert.rejects(fog.request('GET', '/hosts', { query: { [key]: 5 } }), FogError, key);
  }
  assert.equal(server.requests.length, 0);
  await fog.request('GET', '/hosts', { query: { 'filter[id][gt]': 5, 'filter[name]': 'a' } });
});

test('DT-7 an upload that is not a map of fields raises', async (t) => {
  const server = await stub(t, json(200, {}));
  for (const body of ['abc', new Map([['snapinFiles', 'a']]), new Blob(['a']), null, ['a']]) {
    await assert.rejects(client(server).storageGroups.uploadSnapinFiles(1, body), FogError, String(body));
  }
  assert.equal(server.requests.length, 0);
});

test('CL-11 a character of a secret is found however the server writes it', async (t) => {
  const token = 'fog_a*b~c/d';
  const spelled = ['fog_a*b~c/d', 'fog_a%2Ab~c%2Fd', 'fog%5fa%2ab%7ec%2fd', 'fog_a*b~c\\/d', 'fog_a*b~c\\u002Fd'];
  const server = await stub(t, { status: 400, body: spelled.join(' ') });
  const error = await caught(client(server, { credential: new StaticToken(token) }).hosts.get(5));
  assert.equal(error.body, spelled.map(() => '[redacted]').join(' '));
});

test('RT-4 a header value that cannot be sent raises FogError on every method', async (t) => {
  const server = await stub(t, json(200, {}));
  const headers = { 'Idempotency-Key': 'a\nb' };
  for (const method of ['PATCH', 'POST']) {
    const error = await caught(client(server).request(method, '/x', { headers, body: {} }));
    assert.ok(error instanceof FogError && !error.message.includes('a\nb'), method);
  }
  assert.equal(server.requests.length, 0);
});

const gate = () => {
  let open;
  const opened = new Promise((resolve) => { open = resolve; });
  return { open, opened };
};
const keyless = (fog, path) => fog.request('POST', path, { body: {}, idempotencyKey: false });

test('CR-6 a late 401 on an older token does not hide that the last one was refused', async (t) => {
  const late = gate();
  const server = await stub(t, async (request) => {
    if (request.url.endsWith('/slow')) await late.opened;
    return request.headers.authorization === 'Bearer t3' ? json(200, {}) : revoked();
  });
  const told = [];
  const fog = client(server, { credential: { getToken: async ({ rejected }) => {
    told.push(rejected);
    return `t${told.length}`;
  } } });
  const slow = caught(keyless(fog, '/slow'));
  await server.received(1);
  await caught(keyless(fog, '/fast'));
  late.open();
  await slow;
  await keyless(fog, '/next');
  assert.deepEqual(told, [undefined, undefined, 't2']);
});

test('CR-4 a token refused while an early refresh fails is not used again', async (t) => {
  const [late, refresh] = [gate(), gate()];
  let asked = 0;
  const server = await stub(t, async (request) => {
    if (isToken(request)) {
      asked += 1;
      if (asked === 2) {
        await refresh.opened;
        return problem(500, 'server.error');
      }
      return token(`at-${asked}`);
    }
    if (request.url.endsWith('/slow')) await late.opened;
    return request.headers.authorization === 'Bearer at-3' ? json(200, {}) : revoked();
  });
  const clock = fakeClock();
  const fog = client(server, { clock, credential: new ClientCredentials('id', 'secret') });
  const slow = caught(keyless(fog, '/slow'));
  await server.received(2);
  clock.time += 3400 * 1000;
  const next = keyless(fog, '/next');
  await server.received(3);
  late.open();
  await slow;
  refresh.open();
  assert.equal((await next).status, 200);
});

test('DT-4 an empty answer to the confirming read raises the 412', async (t) => {
  const server = await stub(t, json(200, { id: 5, description: 'a' }, { etag: '"v1"' }), drop(),
    problem(412, 'request.precondition_failed'), { status: 200, body: '' });
  const error = await caught(client(server).hosts.modify(5, () => ({ description: 'b' })));
  assert.ok(error instanceof FogPreconditionFailedError, String(error));
});
