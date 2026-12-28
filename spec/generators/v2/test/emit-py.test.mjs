// MIT License
// Copyright (c) 2026 FOG Project

import assert from 'node:assert/strict';
import { mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import * as py from '../emit-py.mjs';
import { generate } from '../generate.mjs';
import { read } from '../reader.mjs';

const json = async (path) => JSON.parse(await readFile(new URL(path, import.meta.url), 'utf8'));
const config = await json('../../v2.config.json');
const { rules } = config;
const ref = (name) => ({ $ref: `#/components/schemas/${name}` });
const answer = (name) => ({ content: { 'application/json': { schema: ref(name) } } });
const body = (name) => ({ required: true, ...answer(name) });
const id = { $ref: '#/components/parameters/Id' };
const cursor = { $ref: '#/components/parameters/Cursor' };
const once = { $ref: '#/components/parameters/Key' };
const match = { $ref: '#/components/parameters/Match' };
const object = (properties, required) => ({ type: 'object', properties, ...(required ? { required } : {}) });
const text = { type: 'string' };

const probe = () => ({
  openapi: '3.1.0',
  info: { title: 'Probe', 'x-fog-stability': 'preview' },
  servers: [{ url: '/fog/api/v2' }],
  security: [{ bearerAuth: [] }],
  paths: {
    '/widget-kinds': {
      get: { operationId: 'WidgetKind_List', summary: 'Says "all" \\ of it.', parameters: [cursor],
        responses: { 200: answer('WidgetList') } },
      post: { operationId: 'WidgetKind_Create', parameters: [once], requestBody: body('WidgetCreate'),
        responses: { 201: answer('Widget') } },
    },
    '/widget-kinds/{id}': {
      get: { operationId: 'WidgetKind_Get', parameters: [id], responses: { 200: answer('Widget'), 304: {} } },
      patch: { operationId: 'WidgetKind_Patch', parameters: [id, match], requestBody: body('WidgetPatch'),
        responses: { 200: answer('Widget') } },
    },
    '/widget-kinds/{id}/actions/spin-up': {
      post: { operationId: 'WidgetKind_SpinUp', parameters: [id, once], responses: { 204: {} } },
    },
  },
  components: {
    parameters: {
      Id: { name: 'id', in: 'path', schema: { type: 'integer' } },
      Cursor: { name: 'cursor', in: 'query', schema: text },
      Key: { name: 'Idempotency-Key', in: 'header', schema: text },
      Match: { name: 'If-Match', in: 'header', schema: text },
    },
    securitySchemes: { bearerAuth: { type: 'http', scheme: 'bearer' } },
    schemas: {
      Problem: object({ code: ref('ProblemCode') }),
      ProblemCode: { type: 'string', enum: [...rules.auth.refreshCodes, ...rules.delete.notGoneCodes,
        ...rules.retry.neverRetryCodes, ...rules.retry.retryCodes.map(({ code }) => code)] },
      Page: object({ total: { type: 'integer' }, nextCursor: { type: ['string', 'null'] },
        prevCursor: { type: ['string', 'null'] } }),
      Kind: { type: 'string', enum: ['a', 'b"c'] },
      Widget: object({ id: { type: 'integer', readOnly: true }, return: text, kind: ref('Kind') }, ['id']),
      WidgetCreate: object({ name: { ...text, description: 'Its name.' }, kind: ref('Kind') }, ['name']),
      WidgetPatch: object({ return: text, kind: ref('Kind') }),
      WidgetList: object({ data: { type: 'array', items: ref('Widget') }, page: ref('Page') }),
    },
  },
});

const emitted = (change = () => {}) => {
  const document = probe();
  change(document, document.components.schemas);
  return py.emit(read(document, config));
};
const fails = (change, what) => assert.throws(() => emitted(change), what);

test('types: open enums, required and optional keys, keys that are no Python name', () => {
  const types = emitted().get('types.py');
  assert.match(types, /^Kind: TypeAlias = Literal\["a", 'b"c'\] \| str$/m);
  // The server sends every field of an answer.
  assert.match(types, /^_WidgetKeys = TypedDict\("_WidgetKeys", \{"return": "str"\}\)$/m);
  assert.match(types, /^class Widget\(_WidgetKeys\):\n {4}id: int\n {4}kind: Kind$/m);
  assert.match(types,
    /^class _WidgetCreateRequired\(TypedDict\):\n {4}name: str\n {4}"""Its name\."""\n\n\nclass WidgetCreate\(_WidgetCreateRequired, total=False\):\n {4}kind: Kind$/m);
  assert.match(types, /^_WidgetPatchOptionalKeys = TypedDict\(.*, total=False\)$/m);
  // With `fields`, only the id is sure.
  assert.match(types, /^class _WidgetPartialRequired\(TypedDict\):\n {4}id: int$/m);
  assert.match(types, /^__all__ = \[\n {4}"Kind",\n {4}"Page",\n/m);
  assert.doesNotMatch(types, /^ {4}"_/m);
});

test('resources: names in snake_case, and the text of the document', () => {
  const resources = emitted().get('resources.py');
  assert.match(resources, /^ {4}widget_kinds: WidgetKindsResource$/m);
  assert.match(resources, /^ {4}def spin_up\(\n {8}self,\n {8}id: int,\n {8}\*,\n {8}idempotency_key: /m);
  assert.match(resources, /self\._at\(id, "\/actions\/spin-up"\)/);
  assert.match(resources, /^ {4}_writable = \("return", "kind"\)$/m);
  assert.match(resources, /Says 'all' \\\\ of it\./);
});

test('a part of one object is read and changed by methods of its resource', () => {
  const resources = emitted((d, s) => {
    s.PartList = object({ parts: { type: 'array', items: text } }, ['parts']);
    s.PartChange = object({ code: text }, ['code']);
    d.paths['/widget-kinds/{id}/spare-parts'] = {
      get: { operationId: 'WidgetKind_GetSpareParts', parameters: [id], responses: { 200: answer('PartList') } },
      post: { operationId: 'WidgetKind_SetSparePart', parameters: [id], requestBody: body('PartChange'),
        responses: { 204: {} } },
    };
  }).get('resources.py');
  const [, read, change] = /( {4}def get_spare_parts\([\s\S]*?)\n( {4}def set_spare_part\([\s\S]*?\n {8}\)\n)/.exec(resources);
  assert.match(read, /^ {8}self,\n {8}id: int,\n {8}\*,\n {8}timeout: /m);
  assert.match(read, /\) -> Result\[t\.PartList\]:/);
  assert.match(read, /_transport\.send\(\n {12}"GET",\n {12}self\._at\(id, "\/spare-parts"\),/);
  assert.doesNotMatch(read, /idempotency_key/);
  assert.match(change, /^ {8}id: int,\n {8}body: t\.PartChange,$/m);
  assert.match(change, /\) -> Result\[None\]:/);
  assert.match(change, /self\._write\(\n {12}"POST",\n {12}self\._at\(id, "\/spare-parts"\),\n {12}body,/);
});

test('a paged list of one object takes its id, and its rows need none', () => {
  const files = emitted((d, s) => {
    s.LogFile = object({ path: text, name: text }, ['path']);
    s.LogFileList = object({ data: { type: 'array', items: ref('LogFile') }, page: ref('Page') });
    d.paths['/widget-kinds/{id}/log-files'] = { get: { operationId: 'WidgetKind_ListLogFiles', parameters: [id, cursor],
      responses: { 200: answer('LogFileList') } } };
  });
  assert.match(files.get('resources.py'), /^ {4}widget_kinds_log_files: WidgetKindsLogFilesResource$/m);
  assert.match(files.get('resources.py'),
    /^class WidgetKindsLogFilesResource\(\n {4}ListOfOneMethods\[.*\],\n\):$/m);
  assert.match(files.get('resources.py'), /^ {4}_path = "\/widget-kinds\/\{id\}\/log-files"$/m);
  // With `fields`, what the schema requires is there.
  assert.match(files.get('types.py'), /^class _LogFilePartialRequired\(TypedDict\):\n {4}path: str$/m);
  assert.match(files.get('types.py'), /any key but path may be missing/);
});

test('no line is longer than the formatter allows', () => {
  const name = 'WidgetLongName';
  const long = '/remote-export/mac-address-associations';
  const resources = emitted((d, s) => {
    s[name] = object({ id: { type: 'integer' } });
    s[`${name}Page`] = object({ data: { type: 'array', items: ref(name) }, page: ref('Page') });
    d.paths['/remote-export/widgets'] = { get: { operationId: 'Widget_PeerExport', parameters: [cursor],
      responses: { 200: answer(`${name}Page`) } } };
    d.paths[long] = { get: { ...d.paths['/remote-export/widgets'].get, operationId: 'Other_PeerExport' } };
  }).get('resources.py');
  assert.match(resources, /^class RemoteExportWidgetsResource\(\n {4}ListMethods\[.*\],\n\):$/m);
  assert.match(resources, /= RemoteExportMacAddressAssociationsResource\(\n {12}transport\n {8}\)$/m);
  assert.ok(resources.split('\n').every((line) => line.length <= 100));
});

test('exactly one of two properties is a union of two types', () => {
  const types = emitted((d, s) => {
    s.WidgetCreate = { ...object({ file: text, 'file[]': text }), minProperties: 1, maxProperties: 1 };
  }).get('types.py');
  assert.match(types, /^class _WidgetCreate1\(TypedDict\):\n {4}file: str$/m);
  assert.match(types, /^_WidgetCreate2 = TypedDict\("_WidgetCreate2", \{"file\[\]": "str"\}\)$/m);
  assert.match(types, /^WidgetCreate: TypeAlias = _WidgetCreate1 \| _WidgetCreate2$/m);
});

test('a name Python cannot use fails', () => {
  fails((d, s) => { s.Literal = object({ a: text }); }, /not usable as a Python type name/);
  fails((d, s) => { s.WidgetPartial = object({ a: text }); }, /WidgetPartial clashes/);
  fails((d) => { d.paths['/widget-kinds/{id}/actions/spin-up'].post.operationId = 'WidgetKind_Import'; },
    /import is not usable as a Python method name/);
  fails((d) => {
    d.paths = { '/request': { get: { operationId: 'Request_List', parameters: [cursor],
      responses: { 200: answer('WidgetList') } } } };
  }, /request clashes with a client member/);
});

test('rules come from the configuration', () => {
  assert.match(emitted().get('rules.py'), /^RETRY_STATUSES = \(429, 503\)$/m);
  const document = probe();
  const changed = structuredClone(config);
  changed.rules.retry.maxRetries = 7;
  assert.match(py.emit(read(document, changed)).get('rules.py'), /^RETRY_MAX_RETRIES = 7$/m);
});

test('the committed output matches the pinned document, and two runs give the same bytes', async () => {
  const document = await json('../../../openapi/fog-v2.json');
  const directory = fileURLToPath(new URL('../../../../python-v2/src/fogsdk_v2/_generated/', import.meta.url));
  assert.deepEqual(await generate({ document, config, directory, emitter: py, check: true }), []);
  assert.deepEqual([...py.emit(read(document, config))], [...py.emit(read(document, config))]);
});

test('--check ignores what Python leaves in the directory', async (t) => {
  const directory = await mkdtemp(join(tmpdir(), 'fog-gen-'));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const run = (check) => generate({ document: probe(), config, directory, emitter: py, check });
  await run(false);
  await mkdir(join(directory, '__pycache__'));
  assert.deepEqual(await run(true), []);
  await writeFile(join(directory, 'old.py'), `${py.header}# stale\n`);
  assert.deepEqual(await run(true), ['old.py']);
});
