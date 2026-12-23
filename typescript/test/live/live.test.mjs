// MIT License
// Copyright (c) 2026 FOG Project
//
// Runs the client against the scratch FOG of ci/scratch-fog. It creates and
// deletes hosts, so it refuses a server that is not on loopback.
//
// FOG_SCRATCH_ENV names the scratch.env file. Default: ci/scratch-fog/.work.

import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import {
  ClientCredentials, FogAuthenticationError, FogClient, FogNotFoundError, FogPreconditionFailedError,
  FogConnectionError, FogValidationError, StaticToken,
} from '../../dist/index.js';

const file = process.env.FOG_SCRATCH_ENV
  ?? new URL('../../../ci/scratch-fog/.work/scratch.env', import.meta.url);
const env = Object.fromEntries(readFileSync(file, 'utf8').trim().split('\n')
  .map((line) => [line.slice(0, line.indexOf('=')), line.slice(line.indexOf('=') + 1)]));
assert.ok(['127.0.0.1', '[::1]', 'localhost'].includes(new URL(env.FOG_URL).hostname),
  'FOG_URL is not a loopback address');

const ca = readFileSync(env.FOG_CA, 'utf8');
const connect = (credential, options = {}) =>
  new FogClient({ baseUrl: env.FOG_URL, credential, ca, ...options });
const token = connect(new StaticToken(env.FOG_TOKEN));
const oauth = connect(new ClientCredentials(env.FOG_OAUTH_CLIENT_ID, env.FOG_OAUTH_CLIENT_SECRET));
const caught = (promise) => promise.then(() => assert.fail('no error'), (error) => error);

for (const [name, fog] of [['a token', token], ['client credentials', oauth]]) {
  test(`create, read, change and delete a host with ${name}`, async (t) => {
    const made = await fog.hosts.create({ name: `ts${randomUUID().slice(0, 8)}` });
    const id = made.data.id;
    t.after(() => token.hosts.delete(id).catch(() => {}));
    assert.equal(made.status, 201);

    const read = await fog.hosts.get(id);
    assert.ok(read.etag && read.requestId);
    await fog.hosts.patch(id, { description: 'one' }, { ifMatch: read.etag });
    const stale = await caught(fog.hosts.patch(id, { description: 'two' }, { ifMatch: read.etag }));
    assert.ok(stale instanceof FogPreconditionFailedError, String(stale));
    assert.equal(stale.status, 412);

    const saved = await fog.hosts.modify(id, (host) => ({ description: `${host.description}!` }));
    assert.equal(saved.data.description, 'one!');

    await fog.hosts.delete(id);
    const gone = await caught(fog.hosts.get(id));
    assert.ok(gone instanceof FogNotFoundError, String(gone));
    assert.ok(gone.requestId);
  });
}

test('a list reads every cursor page', async (t) => {
  const prefix = `tl${randomUUID().slice(0, 6)}`;
  const ids = [];
  t.after(() => Promise.all(ids.map((id) => token.hosts.delete(id))));
  for (let n = 0; n < 5; n += 1) ids.push((await token.hosts.create({ name: `${prefix}-${n}` })).data.id);
  const seen = [];
  const query = { filter: { name: { like: `${prefix}*` } }, sort: ['name'], limit: 2 };
  for await (const host of token.hosts.list(query)) seen.push(host.id);
  assert.deepEqual(seen, ids);
});

test('the same POST twice with one key makes one host', async (t) => {
  const [name, idempotencyKey] = [`tk${randomUUID().slice(0, 8)}`, randomUUID()];
  const first = await token.hosts.create({ name }, { idempotencyKey });
  t.after(() => token.hosts.delete(first.data.id));
  const second = await token.hosts.create({ name }, { idempotencyKey });
  assert.equal(second.data.id, first.data.id);
});

test('FOG refusals become the right error class', async () => {
  const refused = await caught(connect(new StaticToken(`fog_${'0'.repeat(40)}`)).hosts.get(1));
  assert.ok(refused instanceof FogAuthenticationError, String(refused));
  const invalid = await caught(token.hosts.create({ name: '' }));
  assert.ok(invalid instanceof FogValidationError, String(invalid));
  assert.ok(invalid.errors.length > 0);
});

test('without the CA the certificate is refused', async () => {
  const error = await caught(connect(new StaticToken(env.FOG_TOKEN), { ca: undefined, maxRetries: 0 }).hosts.get(1));
  assert.ok(error instanceof FogConnectionError, String(error));
});

test('a webhook is made, its secret is rotated, and it is deleted', async (t) => {
  const made = await token.webhooks.create({ name: `tw${randomUUID().slice(0, 8)}`, url: 'https://example.com/in' });
  const { id, secret } = made.data;
  t.after(() => token.webhooks.delete(id).catch(() => {}));
  assert.equal(made.status, 201);
  assert.equal(made.data.apiVersion, 'v2');
  assert.ok(secret);
  const rotated = await token.webhooks.rotateSecret(id);
  assert.ok(rotated.data.secret && rotated.data.secret !== secret);
  await token.webhooks.delete(id);
  assert.ok(await caught(token.webhooks.get(id)) instanceof FogNotFoundError);
});

test('an agent token is made and deleted', async (t) => {
  const made = await token.agentTokens.create(
    { name: `ta${randomUUID().slice(0, 8)}`, expiresTime: new Date(Date.now() + 3_600_000).toISOString() });
  const { id } = made.data;
  t.after(() => token.agentTokens.delete(id).catch(() => {}));
  assert.ok(made.data.token);
  await token.agentTokens.delete(id);
  const names = [];
  for await (const row of token.agentTokens.list()) names.push(row.id);
  assert.ok(!names.includes(id));
});
