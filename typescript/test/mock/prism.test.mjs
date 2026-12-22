// MIT License
// Copyright (c) 2026 FOG Project
//
// Calls every generated operation once against a mock made from the pinned
// document. Prism lists what does not match in the sl-violations header. A
// request violation fails the test. A response violation is Prism's own
// example value, so it is only counted.

import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { createServer, request as forward } from 'node:http';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { FogClient, StaticToken } from '../../dist/index.js';
import { resourceTable } from '../../dist/generated/resources.js';

const file = (path) => fileURLToPath(new URL(path, import.meta.url));
const prism = file('../../../spec/tools/prism/node_modules/@stoplight/prism-cli/dist/index.js');
const spec = file('../../../spec/openapi/fog-v2.json');
const document = JSON.parse(readFileSync(spec, 'utf8'));
const gaps = JSON.parse(readFileSync(file('../../../spec/fixtures/prism-gaps.json'), 'utf8'));

// The smallest value the schema accepts, from its required fields.
const sample = (schema) => {
  if (schema.$ref) return sample(document.components.schemas[schema.$ref.split('/').pop()]);
  if (schema.anyOf) return sample(schema.anyOf[0]);
  if (schema.enum) return schema.enum.find(Boolean);
  const type = [schema.type].flat()[0];
  if (type === 'object') {
    // "One of these" has no required list: minProperties says how many to take.
    const names = schema.required ?? Object.keys(schema.properties ?? {}).slice(0, schema.minProperties ?? 0);
    return Object.fromEntries(names.map((name) => [name, sample(schema.properties[name])]));
  }
  if (type === 'array') return [sample(schema.items)];
  if (type === 'integer' || type === 'number') return schema.minimum ?? 1;
  if (type === 'boolean') return true;
  if (schema.format === 'binary') return { name: 'a.sh', data: new Blob(['echo a']) };
  if (schema.format === 'date-time') return '2027-01-01T00:00:00Z';
  if (schema.format === 'date') return '2027-01-01';
  // The MAC pattern, the one pattern a required list of strings has.
  if (schema.pattern?.includes('(:[0-9A-Fa-f]{2}){5}')) return '00:11:22:33:44:55';
  return 'a'.repeat(Math.max(1, schema.minLength ?? 1));
};

const bodyOf = (path, method) => {
  const content = document.paths[path][method.toLowerCase()].requestBody?.content;
  return content ? sample(Object.values(content)[0].schema) : undefined;
};

async function mock(t) {
  assert.ok(existsSync(prism), 'Prism is not installed: run "npm ci" in spec/tools/prism');
  const child = spawn(process.execPath, [prism, 'mock', '-p', '0', '-h', '127.0.0.1', spec], {
    env: { ...process.env, SCARF_ANALYTICS: 'false', NO_COLOR: '1' },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  t.after(() => child.kill('SIGKILL'));
  const upstream = await new Promise((resolve, reject) => {
    let log = '';
    const read = (chunk) => {
      if (log === null) return;
      log += chunk;
      const found = /listening on (http:\/\/127\.0\.0\.1:\d+)/.exec(log);
      if (found) {
        log = null;
        resolve(found[1]);
      }
    };
    child.stdout.on('data', read);
    child.stderr.on('data', read);
    child.on('exit', (code) => reject(new Error(`Prism ended with ${code}: ${log?.slice(-2000)}`)));
  });
  // Prism serves the paths at its root, so this drops the web root and /api/v2.
  const proxy = createServer((incoming, outgoing) => {
    const target = new URL(incoming.url.replace('/fog/api/v2', ''), upstream);
    const onward = forward(target, { method: incoming.method, headers: incoming.headers }, (answer) => {
      outgoing.writeHead(answer.statusCode, answer.headers);
      answer.pipe(outgoing);
    });
    onward.on('error', () => outgoing.destroy());
    incoming.pipe(onward);
  });
  await new Promise((resolve) => proxy.listen(0, '127.0.0.1', resolve));
  t.after(() => {
    proxy.closeAllConnections();
    proxy.close();
  });
  return `http://127.0.0.1:${proxy.address().port}/fog`;
}

test('every generated operation is accepted by the mock and its answer parses', { timeout: 600_000 }, async (t) => {
  const fog = new FogClient({
    baseUrl: await mock(t),
    allowHttp: true,
    credential: new StaticToken('fog_mock'),
    maxRetries: 0,
  });
  const failures = {};
  const responseOnly = new Set();
  let called = 0;
  const check = (operationId, headers) => {
    const violations = JSON.parse(headers.get('sl-violations') ?? '[]');
    const request = violations.filter((violation) => violation.location?.[0] !== 'response');
    assert.deepEqual(request, [], 'the request does not match the document');
    if (violations.length) responseOnly.add(operationId);
  };
  for (const [accessor, entry] of Object.entries(resourceTable)) {
    for (const [name, op] of Object.entries(entry.operations)) {
      const path = `${entry.path}${op.path}`;
      const { operationId } = document.paths[path][op.method.toLowerCase()];
      const resource = fog[accessor];
      called += 1;
      try {
        if (op.kind === 'list') {
          const query = { limit: 2, sort: ['id'], fields: ['id'], filter: { id: 1 } };
          const { value } = await resource.list(query).byPage().next();
          check(operationId, value.headers);
          assert.ok(Array.isArray(value.data));
        } else {
          const args = [];
          if (op.id) args.push(1);
          if (op.body) args.push(bodyOf(path, op.method));
          const answer = await resource[name](...args);
          check(operationId, answer.headers);
          assert.ok(answer.status >= 200 && answer.status < 300);
          if (answer.status !== 204 && !(answer.status === 202 && answer.data === undefined)) {
            assert.equal(typeof answer.data, 'object');
          }
        }
      } catch (error) {
        failures[operationId] =
          `${error.status ?? ''} ${error.headers?.get('sl-violations') ?? error.message}`.slice(0, 500);
      }
    }
  }
  const expected = Object.values(document.paths).reduce((n, item) => n + Object.keys(item).length, 0);
  assert.equal(called, expected);
  t.diagnostic(`operations called: ${called}; listed gaps: ${Object.keys(gaps).length}`);
  t.diagnostic(`answers with a response violation: ${[...responseOnly].join(', ') || 'none'}`);
  const unlisted = Object.fromEntries(Object.entries(failures).filter(([id]) => !(id in gaps)));
  assert.deepEqual(unlisted, {}, 'unlisted failures');
  assert.deepEqual(Object.keys(gaps).filter((id) => !(id in failures)), [], 'listed gaps that now pass');
});
