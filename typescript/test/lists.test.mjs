// MIT License
// Copyright (c) 2026 FOG Project

import assert from 'node:assert/strict';
import { test } from 'node:test';
import { StaticToken } from '../dist/index.js';
import { buildResource } from '../dist/core/resource.js';
import { Transport } from '../dist/core/transport.js';
import { client, fakeClock, json, page, stub } from './stub.mjs';

const query = (request) => new URL(request.url, 'http://x').searchParams;
const all = async (iterable) => {
  const out = [];
  for await (const item of iterable) out.push(item);
  return out;
};

test('PG-1 list() iterates items and reads a page only when it is needed', async (t) => {
  const server = await stub(t, page([{ id: 1 }, { id: 2 }], 'c2'), page([{ id: 3 }]));
  const items = client(server).hosts.list()[Symbol.asyncIterator]();
  assert.equal(server.requests.length, 0);
  assert.equal((await items.next()).value.id, 1);
  assert.equal((await items.next()).value.id, 2);
  assert.equal(server.requests.length, 1);
  assert.equal((await items.next()).value.id, 3);
  assert.equal(server.requests.length, 2);
  assert.equal((await items.next()).done, true);
});

test('PG-2 nextCursor is followed until null; a short or empty page is not the end', async (t) => {
  const server = await stub(t, page([{ id: 1 }], 'c2'), page([], 'c3'), page([{ id: 3 }]));
  assert.deepEqual((await all(client(server).hosts.list())).map((h) => h.id), [1, 3]);
  assert.deepEqual(server.requests.map((r) => query(r).get('cursor')), [null, 'c2', 'c3']);
});

test('PG-3 byPage() gives the pages with the total and the cursors', async (t) => {
  const server = await stub(t, page([{ id: 1 }, { id: 2 }], 'c2'), page([{ id: 3 }]));
  const pages = await all(client(server).hosts.list().byPage());
  assert.deepEqual(pages.map((p) => [p.data.length, p.total, p.nextCursor, p.prevCursor]),
    [[2, 3, 'c2', null], [1, 3, null, null]]);
});

test('PG-3 a page gives the other fields of its answer', async (t) => {
  const links = { self: '/x' };
  const answer = { serverId: 'aa', version: 1, data: [], page: { total: 0, nextCursor: null, prevCursor: null }, links };
  const server = await stub(t, json(200, answer));
  const [only] = await all(client(server).resource('/remote-export/hosts').list().byPage());
  assert.deepEqual(only.extra, { serverId: 'aa', version: 1, links });
});

test('PG-4 every page sends the same filter, sort, fields and limit', async (t) => {
  const server = await stub(t, page([{ id: 1 }], 'c2'), page([{ id: 2 }]));
  const asked = { filter: { name: { like: 'lab*' } }, sort: ['name'], fields: ['name'], limit: 1 };
  const pager = client(server).hosts.list(asked);
  // A change after the call does not reach a later page.
  asked.filter.name.like = 'other';
  await all(pager);
  const strip = (r) => {
    const out = query(r);
    out.delete('cursor');
    return out.toString();
  };
  assert.equal(strip(server.requests[1]), strip(server.requests[0]));
  assert.equal(query(server.requests[1]).get('filter[name][like]'), 'lab*');
});

test('PG-5 filter sends filter[name]=x and filter[id][gt]=5', async (t) => {
  const server = await stub(t, page([]));
  await all(client(server).hosts.list({ filter: { name: 'x', id: { gt: 5 } } }));
  assert.deepEqual([...query(server.requests[0])], [['filter[name]', 'x'], ['filter[id][gt]', '5']]);
});

test('PG-6 fields and sort are each one comma list', async (t) => {
  const server = await stub(t, page([]));
  await all(client(server).hosts.list({ fields: ['name', 'ip'], sort: ['name', '-id'] }));
  assert.deepEqual(query(server.requests[0]).getAll('fields'), ['name,ip']);
  assert.deepEqual(query(server.requests[0]).getAll('sort'), ['name,-id']);
});

// The pinned document has no list of one object yet, so the entry is made here, as the generator writes it.
test('a list of one object keeps its id on every page', async (t) => {
  const server = await stub(t, page([{ path: '/a' }], 'c2'), page([{ path: '/b' }]));
  const transport = new Transport(
    { baseUrl: server.url, allowHttp: true, credential: new StaticToken('fog_test'), clock: fakeClock() });
  const logs = buildResource(transport, {
    path: '/storage-nodes/{id}/log-files',
    operations: { list: { kind: 'list', method: 'GET', path: '', id: true } },
  });
  const asked = { filter: { name: { like: '*.log' } }, sort: ['name'], fields: ['name'] };
  assert.deepEqual((await all(logs.list(12, asked))).map((row) => row.path), ['/a', '/b']);
  const same = 'filter%5Bname%5D%5Blike%5D=*.log&sort=name&fields=name';
  assert.deepEqual(server.requests.map((r) => r.url), [
    `/fog/api/v2/storage-nodes/12/log-files?${same}`,
    `/fog/api/v2/storage-nodes/12/log-files?${same}&cursor=c2`,
  ]);
  assert.throws(() => logs.list(0), /An id is a whole number/);
  assert.throws(() => logs.list(), /An id is a whole number/);
});
