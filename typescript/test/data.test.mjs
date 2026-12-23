// MIT License
// Copyright (c) 2026 FOG Project

import assert from 'node:assert/strict';
import { test } from 'node:test';
import { FogError, FogPreconditionFailedError } from '../dist/index.js';
import { client, json, problem, stub } from './stub.mjs';

const host = (tag, description = 'a') =>
  json(200, { id: 5, name: 'lab01', description, createdBy: 'fog', extra: 1 },
    { etag: tag, 'fog-request-id': 'r1' });
const stale = () => problem(412, 'request.precondition_failed');
const gone = { status: 204, headers: {}, body: '' };

test('DT-1 an unknown field and an unknown enum value are kept', async (t) => {
  const server = await stub(t, json(200, { id: 1, access: 'something-new', added: { later: true } }));
  const found = await client(server).architectures.get(1);
  assert.equal(found.data.access, 'something-new');
  assert.deepEqual(found.data.added, { later: true });
});

test('DT-2 a result gives its etag, requestId, status and headers', async (t) => {
  const server = await stub(t, host('"v1"'));
  const found = await client(server).hosts.get(5);
  assert.deepEqual([found.etag, found.requestId, found.status], ['"v1"', 'r1', 200]);
  assert.equal(found.headers.get('etag'), '"v1"');
  assert.equal(found.data.name, 'lab01');
});

test('DT-3 replace, patch and delete send ifMatch', async (t) => {
  const server = await stub(t, host('"v2"'), host('"v2"'), gone);
  const fog = client(server);
  await fog.hosts.replace(5, { name: 'a' }, { ifMatch: '"v1"' });
  await fog.hosts.patch(5, { name: 'a' }, { ifMatch: '"v1"' });
  await fog.hosts.delete(5, { ifMatch: '"v1"' });
  assert.deepEqual(server.requests.map((r) => [r.method, r.headers['if-match']]),
    [['PUT', '"v1"'], ['PATCH', '"v1"'], ['DELETE', '"v1"']]);
});

test('DT-3 a 304 gives "not changed", not an error', async (t) => {
  const server = await stub(t, { status: 304, headers: { etag: '"v1"' }, body: '' });
  const found = await client(server).hosts.get(5, { ifNoneMatch: '"v1"' });
  assert.equal(server.requests[0].headers['if-none-match'], '"v1"');
  assert.deepEqual([found.notModified, found.data, found.status, found.etag], [true, undefined, 304, '"v1"']);
});

test('DT-4 modify() gets, changes and patches with If-Match', async (t) => {
  const server = await stub(t, host('"v1"'), host('"v2"'));
  const saved = await client(server).hosts.modify(5, (h) => ({ description: `${h.description}!` }));
  assert.deepEqual(server.requests.map((r) => r.method), ['GET', 'PATCH']);
  assert.equal(server.requests[1].headers['if-match'], '"v1"');
  assert.deepEqual(JSON.parse(server.requests[1].text), { description: 'a!' });
  assert.equal(saved.etag, '"v2"');
});

test('DT-4 a 412 raises by default', async (t) => {
  const server = await stub(t, host('"v1"'), stale, host('"v2"'));
  await assert.rejects(client(server).hosts.modify(5, () => ({ name: 'b' })), FogPreconditionFailedError);
  assert.deepEqual(server.requests.map((r) => r.method), ['GET', 'PATCH']);
});

test('DT-4 the caller can ask for new tries, each from a new read', async (t) => {
  const server = await stub(t, host('"v1"'), stale, host('"v2"', 'b'), host('"v3"'));
  await client(server).hosts.modify(5, (h) => ({ description: `${h.description}!` }), { preconditionRetries: 1 });
  assert.equal(server.requests[3].headers['if-match'], '"v2"');
  assert.deepEqual(JSON.parse(server.requests[3].text), { description: 'b!' });
});

test('DT-4 modify() does not write when the read has no ETag', async (t) => {
  const server = await stub(t, json(200, { id: 5 }));
  await assert.rejects(client(server).hosts.modify(5, () => ({ name: 'b' })), /ETag/);
  assert.equal(server.requests.length, 1);
});

test('DT-5 modify() sends what change returns', async (t) => {
  const server = await stub(t, host('"v1"'), host('"v2"'));
  await client(server).hosts.modify(5, (h) => ({ name: h.name, description: h.description }));
  assert.deepEqual(JSON.parse(server.requests[1].text), { name: 'lab01', description: 'a' });
});

test('ER-6 a success answer that is not JSON, or a list that is not a page, raises FogApiError', async (t) => {
  const list = async (fog) => {
    for await (const row of fog.hosts.list()) void row;
  };
  // A page that does not say whether there is another one would end the list early.
  for (const [body, act] of [['<html>', (fog) => fog.hosts.get(5)], ['{"data":1}', list],
    ['{"data":[],"page":{}}', list]]) {
    const server = await stub(t, { status: 200, headers: { 'content-type': 'application/json' }, body });
    await assert.rejects(act(client(server)), { name: 'FogApiError', status: 200 });
  }
});

test('DT-6 an id that is not a whole number above 0 raises and nothing is sent', async (t) => {
  const server = await stub(t, json(200, {}));
  const fog = client(server);
  for (const id of [0, -1, 1.5, NaN, 2 ** 53, '5', undefined]) {
    await assert.rejects(fog.hosts.get(id), FogError, String(id));
    await assert.rejects(fog.hosts.delete(id), FogError, String(id));
  }
  assert.equal(server.requests.length, 0);
});

test('DT-7 a multipart field takes a file, a named file, a list or text', async (t) => {
  const server = await stub(t, json(200, {}));
  const fog = client(server);
  await fog.request('POST', '/x', { body: undefined });
  await fog.storageGroups.uploadSnapinFiles(1, { snapinFiles: { name: 'a.sh', data: new Blob(['echo a']) } });
  await fog.storageGroups.uploadSnapinFiles(1, { 'snapinFiles[]': [new Blob(['b']), new Blob(['c'])] });
  const [, one, two] = server.requests;
  assert.equal(one.text.match(/name="snapinFiles"; filename="a\.sh"/g).length, 1);
  assert.equal(two.text.match(/name="snapinFiles\[\]"/g).length, 2);
});

test('CL-12 resource() gives every method for a plugin path, with no writable or masked field', async (t) => {
  const row = (tag, name) => json(200, { id: 5, name }, { etag: tag });
  const server = await stub(t, row('"v1"', 'a'), row('"v2"', 'b'));
  const widgets = client(server).resource('/ext/widgets');
  assert.deepEqual(Object.keys(widgets).sort(), ['create', 'delete', 'get', 'list', 'modify', 'patch', 'replace']);
  const saved = await widgets.modify(5, () => ({ anything: 'b' }));
  assert.equal(saved.etag, '"v2"');
  assert.deepEqual(server.requests.map((r) => r.url), ['/fog/api/v2/ext/widgets/5', '/fog/api/v2/ext/widgets/5']);
});
