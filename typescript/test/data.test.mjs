// MIT License
// Copyright (c) 2026 FOG Project

import assert from 'node:assert/strict';
import { test } from 'node:test';
import { FogPreconditionFailedError } from '../dist/index.js';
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
  // The read after the 412 only looks for the values that were sent.
  assert.deepEqual(server.requests.map((r) => r.method), ['GET', 'PATCH', 'GET']);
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

test('DT-5 modify() sends only the writable fields', async (t) => {
  const server = await stub(t, host('"v1"'), host('"v2"'));
  await client(server).hosts.modify(5, (h) => h);
  assert.deepEqual(JSON.parse(server.requests[1].text), { name: 'lab01', description: 'a' });
});
