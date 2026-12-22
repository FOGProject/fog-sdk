// MIT License
// Copyright (c) 2026 FOG Project

import assert from 'node:assert/strict';
import { test } from 'node:test';
import { ClientCredentials, StaticToken } from '../dist/index.js';
import { client, fakeClock, json, problem, stub } from './stub.mjs';

const token = (value, expires = 3600) =>
  json(200, { access_token: value, token_type: 'Bearer', expires_in: expires });

// A server that issues at-1, at-2, ... and answers everything else with 200.
const issuer = (expires = 3600) => {
  let issued = 0;
  return (request) =>
    request.url.endsWith('/oauth/token') ? token(`at-${++issued}`, expires) : json(200, { id: 5 });
};

const tokenCalls = (server) => server.requests.filter((r) => r.url.endsWith('/oauth/token'));
const apiCalls = (server) => server.requests.filter((r) => !r.url.endsWith('/oauth/token'));

test('CR-1 a credential is one operation that gives the token', async (t) => {
  const server = await stub(t, () => json(200, { id: 5 }));
  const mine = { getToken: async () => 'fog_mine' };
  await client(server, { credential: mine }).hosts.get(5);
  assert.equal(server.requests[0].headers.authorization, 'Bearer fog_mine');
});

test('CR-2 StaticToken sends the token as Bearer, as it is', async (t) => {
  const server = await stub(t, () => json(200, { id: 5 }));
  await client(server, { credential: new StaticToken('fog_AbC+/=') }).hosts.get(5);
  assert.equal(server.requests[0].headers.authorization, 'Bearer fog_AbC+/=');
});

test('CR-3 client credentials posts a form with HTTP Basic of the form-encoded pair', async (t) => {
  const server = await stub(t, issuer());
  const credential = new ClientCredentials('my id', 'a:b+c', 'host.view image.view');
  await client(server, { credential }).hosts.get(5);
  const [asked] = tokenCalls(server);
  assert.equal(asked.url, '/fog/api/v1/oauth/token');
  assert.equal(asked.method, 'POST');
  assert.equal(asked.headers['content-type'], 'application/x-www-form-urlencoded');
  assert.equal(Buffer.from(asked.headers.authorization.slice(6), 'base64').toString(), 'my+id:a%3Ab%2Bc');
  assert.equal(asked.text, 'grant_type=client_credentials&scope=host.view+image.view');
  assert.equal(apiCalls(server)[0].headers.authorization, 'Bearer at-1');
});

test('CR-4 the token is refreshed min(300 s, lifetime / 2) before it expires', async (t) => {
  for (const [lifetime, early] of [[3600, 300], [120, 60]]) {
    const server = await stub(t, issuer(lifetime));
    const clock = fakeClock();
    const fog = client(server, { clock, credential: new ClientCredentials('id', 'secret') });
    await fog.hosts.get(5);
    clock.time += (lifetime - early) * 1000 - 1;
    await fog.hosts.get(5);
    assert.equal(tokenCalls(server).length, 1);
    clock.time += 1;
    await fog.hosts.get(5);
    assert.equal(tokenCalls(server).length, 2);
  }
});

test('CR-5 calls at the same time share one refresh', async (t) => {
  const server = await stub(t, issuer());
  const fog = client(server, { credential: new ClientCredentials('id', 'secret') });
  await Promise.all([fog.hosts.get(5), fog.hosts.get(5), fog.hosts.get(5)]);
  assert.equal(tokenCalls(server).length, 1);
});

for (const code of ['auth.token_expired', 'auth.token_revoked', 'auth.token_invalid']) {
  test(`CR-6 401 ${code} gets one new token and one more attempt`, async (t) => {
    const issue = issuer();
    const server = await stub(t, (request) =>
      request.headers.authorization === 'Bearer at-1' ? problem(401, code) : issue(request));
    const fog = client(server, { credential: new ClientCredentials('id', 'secret'), maxRetries: 0 });
    await fog.hosts.create({ name: 'a' });
    assert.equal(tokenCalls(server).length, 2);
    const [first, second] = apiCalls(server);
    assert.equal(second.headers['idempotency-key'], first.headers['idempotency-key']);
    assert.equal(second.text, first.text);
  });
}

test('RT-5 a POST without a key is not sent again after a 401', async (t) => {
  const issue = issuer();
  const server = await stub(t, (request) =>
    request.url.endsWith('/oauth/token') ? issue(request) : problem(401, 'auth.token_expired'));
  const fog = client(server, { credential: new ClientCredentials('id', 'secret') });
  await assert.rejects(fog.hosts.create({ name: 'a' }, { idempotencyKey: false }), { status: 401 });
  assert.equal(apiCalls(server).length, 1);
});

test('CR-6 a second 401 is raised, and a static token gets no second attempt', async (t) => {
  const issue = issuer();
  const server = await stub(t, (request) =>
    request.url.endsWith('/oauth/token') ? issue(request) : problem(401, 'auth.token_expired'));
  const fog = client(server, { credential: new ClientCredentials('id', 'secret') });
  await assert.rejects(fog.hosts.get(5), { name: 'FogAuthenticationError' });
  assert.equal(apiCalls(server).length, 2);
  await assert.rejects(client(server).hosts.get(5), { name: 'FogAuthenticationError' });
  assert.equal(apiCalls(server).length, 3);
});

test('CR-7 a token error raises FogAuthenticationError with the RFC 6749 error, once', async (t) => {
  const server = await stub(t,
    { status: 401, headers: { 'content-type': 'application/json' },
      body: '{"error":"invalid_client","error_description":"Client authentication failed."}' });
  const fog = client(server, { credential: new ClientCredentials('id', 'wrong') });
  await assert.rejects(fog.hosts.get(5), {
    name: 'FogAuthenticationError', code: 'invalid_client', status: 401, detail: 'Client authentication failed.',
  });
  assert.equal(server.requests.length, 1);
});

test('CR-7 a problem document from the token endpoint keeps its class and is not retried', async (t) => {
  const server = await stub(t, () => problem(429, 'rate_limit.auth_failures', { 'retry-after': '1' }));
  const fog = client(server, { credential: new ClientCredentials('id', 'wrong') });
  await assert.rejects(fog.hosts.get(5), { name: 'FogRateLimitError', code: 'rate_limit.auth_failures' });
  assert.equal(server.requests.length, 1);
});
