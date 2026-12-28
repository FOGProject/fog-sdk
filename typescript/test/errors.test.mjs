// MIT License
// Copyright (c) 2026 FOG Project

import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import * as sdk from '../dist/index.js';
import { errorClass } from '../dist/core/errors.js';
import { errorFamilies } from '../dist/generated/rules.js';
import { client, drop, problem, stub } from './stub.mjs';

const failing = async (t, answer) => {
  const server = await stub(t, () => answer);
  return client(server, { maxRetries: 0 }).hosts.get(5).then(
    () => assert.fail('no error'), (error) => error);
};

test('ER-1 FogError is the base; connection errors and API errors are apart', async (t) => {
  const server = await stub(t, drop);
  await assert.rejects(client(server, { maxRetries: 0 }).hosts.get(5), (error) =>
    error instanceof sdk.FogConnectionError && error instanceof sdk.FogError && !(error instanceof sdk.FogApiError));
  const answered = await failing(t, problem(500, 'server.internal'));
  assert.ok(answered instanceof sdk.FogApiError && answered instanceof sdk.FogError);
  assert.ok(!(answered instanceof sdk.FogConnectionError));
  assert.ok(new sdk.FogTimeoutError('x') instanceof sdk.FogConnectionError);
});

test('ER-2 FogApiError carries the whole problem, the headers and the body', async (t) => {
  const errors = [{ field: 'name', code: 'validation.required', message: 'Needed.' }];
  const error = await failing(t,
    problem(422, 'validation.invalid', { 'fog-request-id': 'req-1', 'retry-after': '3' }, { errors }));
  assert.deepEqual(
    [error.status, error.code, error.title, error.detail, error.requestId, error.retryAfter],
    [422, 'validation.invalid', 'validation.invalid', 'validation.invalid happened', 'req-1', 3]);
  assert.deepEqual(error.errors, errors);
  assert.equal(error.headers.get('retry-after'), '3');
  assert.equal(JSON.parse(error.body).code, 'validation.invalid');
});

test('ER-3 requestId is FOG-Request-Id, else the end of instance', async (t) => {
  assert.equal((await failing(t, problem(500, 'server.internal', { 'fog-request-id': 'h' }))).requestId, 'h');
  assert.equal((await failing(t, problem(500, 'server.internal'))).requestId, 'from-instance');
});

test('ER-4 the class comes from the family of the code', async (t) => {
  const table = [
    [401, 'auth.unauthenticated', 'FogAuthenticationError'],
    [403, 'auth.forbidden', 'FogPermissionError'],
    [404, 'host.not_found', 'FogNotFoundError'],
    [404, 'imagetransfer.not_found', 'FogNotFoundError'],
    [422, 'validation.invalid', 'FogValidationError'],
    [412, 'request.precondition_failed', 'FogPreconditionFailedError'],
    [409, 'request.conflict', 'FogConflictError'],
    [409, 'resource.duplicate', 'FogConflictError'],
    [409, 'imagetransfer.not_verified', 'FogConflictError'],
    [422, 'idempotency.key_reused', 'FogIdempotencyError'],
    [429, 'rate_limit.exceeded', 'FogRateLimitError'],
    [503, 'server.unavailable', 'FogServerError'],
    [500, 'webhook.anything', 'FogServerError'],
    [400, 'upstream.unavailable', 'FogServerError'],
    [400, 'request.invalid', 'FogRequestError'],
    [400, 'plugin.anything', 'FogPluginError'],
  ];
  for (const [status, code, name] of table) assert.equal(errorClass(status, code).name, name, code);
  assert.equal((await failing(t, problem(403, 'auth.forbidden'))).name, 'FogPermissionError');
});

test('ER-4 every code of the pinned document has a family', () => {
  const document = JSON.parse(readFileSync(new URL('../../spec/openapi/fog-v2.json', import.meta.url)));
  const covered = (code) => errorFamilies.some(({ match }) =>
    match.startsWith('*') ? code.endsWith(match.slice(1))
      : match.endsWith('*') ? code.startsWith(match.slice(0, -1)) : code === match);
  assert.deepEqual(document.components.schemas.ProblemCode.enum.filter((code) => !covered(code)), []);
});

test('ER-5 an unknown code gets its class from the status', async (t) => {
  const error = await failing(t, problem(409, 'brand.new'));
  assert.equal(error.name, 'FogConflictError');
  assert.equal(error.code, 'brand.new');
});

test('ER-5 a proxy HTML page gives a class from the status, never a parse error', async (t) => {
  const html = (status) => ({ status, headers: { 'content-type': 'text/html' }, body: '<html>Bad gateway</html>' });
  for (const [status, name] of [[502, 'FogServerError'], [401, 'FogAuthenticationError'], [418, 'FogRequestError']]) {
    const error = await failing(t, html(status));
    assert.deepEqual([error.name, error.code, error.body], [name, '', '<html>Bad gateway</html>']);
  }
  assert.equal((await failing(t, html(200))).name, 'FogApiError');
});
