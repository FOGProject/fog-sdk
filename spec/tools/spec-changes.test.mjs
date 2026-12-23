// MIT License
// Copyright (c) 2026 FOG Project

import assert from 'node:assert/strict';
import { test } from 'node:test';
import { body, changes, code, lists, same, surface } from './spec-changes.mjs';

const probe = () => ({
  openapi: '3.1.0',
  info: { title: 'FOG', version: '2.0.0', 'x-fog-version': '1.9.0-beta.1' },
  paths: {
    '/hosts': { get: { operationId: 'hosts.list' }, post: { operationId: 'hosts.create' } },
    '/hosts/{id}': { parameters: [{ name: 'id' }], get: { operationId: 'hosts.get' } },
  },
  components: { schemas: { Host: { type: 'object' }, Task: { type: 'object' } }, responses: { Error: {} } },
});
const none = { removed: [], added: [], changed: [] };
const pin = (commit, fogVersion, api = 'v2') => ({
  repo: 'https://github.com/FOGProject/fogproject',
  commit: commit.repeat(40),
  fogVersion,
  documents: [{ api, file: `fog-${api}.json` }],
});
const old = pin('a', '1.9.0-beta.1');
const next = pin('b', '1.9.0-beta.2');

test('another FOG version is no difference, and neither is the order of the keys', () => {
  const after = probe();
  after.info = { 'x-fog-version': '1.9.0-beta.2', version: '2.0.0', title: 'FOG' };
  assert.equal(same(probe(), after), true);
  assert.deepEqual(changes(probe(), after), { operations: none, schemas: none, others: none });
  const spec = (fogVersion, name) => ({ source: { fogVersion }, functions: [{ name }] });
  assert.equal(same(spec('1', 'a'), spec('2', 'a')), true);
  assert.equal(same(spec('1', 'a'), spec('1', 'b')), false);
});

test('another version of the API is a difference', () => {
  const after = probe();
  after.info.version = '2.1.0';
  assert.equal(same(probe(), after), false);
  assert.deepEqual(changes(probe(), after).others.changed, ['info']);
});

test('an added operation and schema', () => {
  const after = probe();
  after.paths['/hosts'].delete = {};
  after.paths['/tasks'] = { get: {} };
  after.components.schemas.Image = {};
  assert.equal(same(probe(), after), false);
  const found = changes(probe(), after);
  assert.deepEqual(found, {
    operations: { ...none, added: ['DELETE /hosts', 'GET /tasks'] },
    schemas: { ...none, added: ['Image'] },
    others: none,
  });
  assert.match(surface(found).join('\n'), /only adds/);
});

test('a removed operation and schema come first, and the text says that they can break users', () => {
  const after = probe();
  delete after.paths['/hosts'].post;
  delete after.components.schemas.Task;
  after.components.schemas.Image = {};
  assert.equal(same(probe(), after), false);
  const found = changes(probe(), after);
  assert.deepEqual(found.operations, { ...none, removed: ['POST /hosts'] });
  assert.deepEqual(found.schemas, { ...none, removed: ['Task'], added: ['Image'] });
  const titles = lists('v2', found).filter((line) => line.startsWith('**'));
  assert.deepEqual(titles, [
    '**Removed operations: can break users (1)**',
    '**Removed schemas: can break users (1)**',
    '**Added schemas (1)**',
  ]);
  assert.match(surface(found).join('\n'), /red check of the public names is right/);
});

test('a changed operation and schema, and a parameter of the path', () => {
  const after = probe();
  after.paths['/hosts'].get.summary = 'All hosts';
  after.paths['/hosts/{id}'].parameters[0].required = true;
  after.components.schemas.Host.required = ['id'];
  after.components.responses.Error.description = 'An error';
  const found = changes(probe(), after);
  assert.deepEqual(found, {
    operations: { ...none, changed: ['GET /hosts', 'GET /hosts/{id}'] },
    schemas: { ...none, changed: ['Host'] },
    others: { ...none, changed: ['components/responses/Error'] },
  });
  assert.match(surface(found).join('\n'), /Read the difference/);
});

test('a name cannot leave its code span', () => {
  assert.equal(code('Host'), '`Host`');
  assert.equal(code('a|*b*_c_[x](y)<b>@me'), '`a|*b*_c_[x](y)<b>@me`');
  assert.equal(code('a`b'), '`` a`b ``');
  assert.equal(code('``` @me'), '```` ``` @me ````');
  assert.equal(code('a\n\n# b\r\u2028\u202ec'), '`a # b c`');
  assert.equal(code('x'.repeat(500)), `\`${'x'.repeat(150)}…\``);
  const after = probe();
  after.components.schemas['a`\n- @me'] = {};
  assert.ok(lists('v2', changes(probe(), after)).includes('- `` a` - @me ``'));
});

test('a list has 30 names and the number of the others', () => {
  const after = probe();
  for (let i = 0; i < 35; i += 1) after.components.schemas[`New${i}`] = {};
  const out = lists('v2', changes(probe(), after));
  assert.ok(out.includes('**Added schemas (35)**'));
  assert.equal(out.filter((line) => line.startsWith('- `')).length, 30);
  assert.ok(out.includes('- and 5 more'));
});

test('the text names both commits, and refuses a value that is not one', () => {
  const written = body(old, next, probe, probe);
  const compare = `https://github.com/FOGProject/fogproject/compare/${'a'.repeat(40)}...${'b'.repeat(40)}`;
  assert.ok(written.includes(`(${compare})`));
  assert.ok(written.includes('No difference.'));
  assert.ok(!written.includes('Decisions') && !written.includes('Public names'));
  const wrong = [
    { commit: 'main' },
    { fogVersion: '1.9 @me' },
    { repo: 'https://example.com/a/b' },
    { repo: 'https://github.com/other/fogproject' },
    { documents: [{ api: 'v2', file: '../secret.json' }] },
  ];
  for (const value of wrong) assert.throws(() => body(old, { ...next, ...value }, probe, probe), /PROVENANCE/);
});

test('the text names each decision that the overlay lacks, and the files of the v1 surface', () => {
  const after = probe();
  after.paths['/new'] = { get: {} };
  const problem = "class 'new' exists in the snapshot but is in no tier.";
  const read = (file) => () => file;
  const written = body(pin('a', '1.9.0', 'v1'), pin('b', '1.9.1', 'v1'), read(probe()), read(after), [problem]);
  assert.ok(written.includes(`- \`${problem}\``));
  assert.ok(written.includes('spec/generators/surface.txt') && written.includes('python/surface.txt'));
});
