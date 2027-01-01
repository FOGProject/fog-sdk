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
});

const names = {
  PowerShell: [
    '# cmdlets: 2\n\nGet-FgHost -> A.IHost\n    -Id*\n    -Name\nGet-FgOld -> A.IOld\n    -Id*\n',
    '# cmdlets: 2\n\nGet-FgHost -> A.IHost2\n    -Id\n    -Page\nGet-FgNew -> A.INew\n    -Id*\n',
  ],
  Python: [
    'export HostApi\napi.HostApi\n    host_list(start: int) -> Any\nmodels.Host\n    id: int*\n    state in [1]\n',
    'export HostApi\nexport NewApi\napi.HostApi\n    host_all(start: int) -> Any\nmodels.Host\n    id: str\n    state in [1]\n',
  ],
};

test('the names that went away come first, then the number of the new ones', () => {
  assert.deepEqual(surface(names), [
    '### Public names of the v1 clients',
    '',
    '**PowerShell names that went away: can break users (2)**',
    '',
    '- `Get-FgHost -Name`',
    '- `Get-FgOld`',
    '',
    '**Python names that went away: can break users (1)**',
    '',
    '- `api.HostApi host_list`',
    '',
    'New names: 2 for PowerShell, 2 for Python.',
    '',
  ]);
  const unchanged = { PowerShell: [names.PowerShell[0], names.PowerShell[0]] };
  assert.deepEqual(surface(unchanged).slice(2), ['New names: 0 for PowerShell.', '']);
});

test('a parameter of a Python method and an enum value that went away', () => {
  const type = "Annotated[Dict[str, int], Field(pattern='a, b(')]";
  const python = [
    `configuration.Configuration()\n    (host: Optional[str], retries: Any)\napi.HostApi\n    host_list(start*: ${type}, length: int) -> Any\nmodels.Host\n    state in ['on', 'off, now', 3]\n`,
    "configuration.Configuration()\n    (host: Optional[str])\napi.HostApi\n    host_list(length*: int, page: int) -> Any\nmodels.Host\n    state in ['on', 4]\n",
  ];
  assert.deepEqual(surface({ Python: python }).slice(2), [
    '**Python names that went away: can break users (4)**',
    '',
    '- `configuration.Configuration retries`',
    '- `api.HostApi host_list start`',
    "- `models.Host state = 'off, now'`",
    '- `models.Host state = 3`',
    '',
    'New names: 2 for Python.',
    '',
  ]);
});

const gone = (count) => ({
  ...names,
  Python: [Array.from({ length: count }, (_, i) => `models.Gone${i}${'x'.repeat(40)}\n`).join(''), ''],
});

test('each name that went away is in the text, those after 30 in a fold', () => {
  const written = body(old, next, probe, probe, gone(100), ['a decision']);
  assert.equal(written.match(/models\.Gone/g).length, 100);
  assert.ok(written.includes('<summary>70 more</summary>'));
  assert.ok(!written.includes('do not fit'));
  assert.ok(written.indexOf('</details>') < written.indexOf('### Decisions'));
});

test('a text that is too long for GitHub says how many names it leaves out', () => {
  const written = body(old, next, probe, probe, gone(5000));
  assert.ok(written.length < 65536);
  const shown = written.match(/models\.Gone/g).length;
  assert.ok(shown > 500);
  assert.ok(written.includes(`${5000 - shown} more do not fit here. Read the difference of \`python/surface.txt\`.`));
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
  const written = body(old, next, probe, probe, names);
  const compare = `https://github.com/FOGProject/fogproject/compare/${'a'.repeat(40)}...${'b'.repeat(40)}`;
  assert.ok(written.includes(`(${compare})`));
  assert.ok(written.includes('No difference.'));
  assert.ok(!written.includes('Decisions'));
  const wrong = [
    { commit: 'main' },
    { fogVersion: '1.9 @me' },
    { repo: 'https://example.com/a/b' },
    { repo: 'https://github.com/other/fogproject' },
    { documents: [{ api: 'v2', file: '../secret.json' }] },
    { documents: [] },
  ];
  for (const value of wrong) assert.throws(() => body(old, { ...next, ...value }, probe, probe, names), /PROVENANCE/);
});

test('the text names each decision that the overlay lacks, and the public names', () => {
  const problem = "class 'new' exists in the snapshot but is in no tier.";
  const written = body(old, next, probe, probe, names, [problem]);
  assert.ok(written.includes(`- \`${problem}\``));
  assert.ok(written.includes('- `Get-FgOld`'));
});
