// MIT License
// Copyright (c) 2026 FOG Project

import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import * as ps from '../emit-ps.mjs';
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
      get: { operationId: 'WidgetKind_List', summary: 'Lists #> them.', parameters: [cursor],
        responses: { 200: answer('WidgetList') } },
      post: { operationId: 'WidgetKind_Create', parameters: [once], requestBody: body('WidgetCreate'),
        responses: { 201: answer('Widget') } },
    },
    '/widget-kinds/{id}': {
      get: { operationId: 'WidgetKind_Get', parameters: [id], responses: { 200: answer('Widget'), 304: {} } },
      patch: { operationId: 'WidgetKind_Patch', parameters: [id, match], requestBody: body('WidgetPatch'),
        responses: { 200: answer('Widget') } },
      delete: { operationId: 'WidgetKind_Delete', parameters: [id, match], responses: { 204: {} } },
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
      Kind: { type: 'string', enum: ['a', "b'c"] },
      Widget: object({ id: { type: 'integer', readOnly: true }, kind: ref('Kind') }, ['id']),
      WidgetCreate: object({ name: { ...text, description: 'Its name.' }, kind: ref('Kind'), debug: text,
        kindId: { type: ['integer', 'null'] }, tags: { type: 'array', items: text } }, ['name']),
      WidgetPatch: object({ kind: ref('Kind') }),
      WidgetList: object({ data: { type: 'array', items: ref('Widget') }, page: ref('Page') }),
    },
  },
});

const emitted = (change = () => {}) => {
  const document = probe();
  change(document, document.components.schemas);
  return ps.emit(read(document, config));
};
const part = (files, name) => {
  const all = files.get('Cmdlets.ps1');
  const start = all.indexOf(`function ${name} {`);
  assert.notEqual(start, -1, name);
  return all.slice(start, all.indexOf('\n}\n', start));
};
const fails = (change, what) => assert.throws(() => emitted(change), what);

test('one function for each operation, and the manifest names them', () => {
  const files = emitted();
  const manifest = files.get('../FogSdk.V2.psd1');
  for (const name of ['Get-FgV2Widget', 'New-FgV2Widget', 'Update-FgV2Widget', 'Edit-FgV2Widget', 'Remove-FgV2Widget',
    'Invoke-FgV2WidgetSpinUp']) {
    assert.ok(part(files, name));
    assert.ok(manifest.includes(`'${name}'`), name);
  }
  assert.ok(manifest.includes("'Connect-FgV2Server'"));
});

test('a list offers only the query that its operation takes', () => {
  const list = (more) => part(emitted((d) => {
    d.components.schemas.WidgetExport = object({ id: { type: 'integer' } });
    d.components.schemas.WidgetExportPage = object({
      data: { type: 'array', items: ref('WidgetExport') }, page: ref('Page') });
    const get = { ...d.paths['/widget-kinds'].get, operationId: 'Widget_PeerExport' };
    get.responses = { 200: { content: { 'application/json': { schema: ref('WidgetExportPage') } } } };
    get.parameters = [...get.parameters, ...more];
    d.paths['/remote-export/widgets'] = { get };
  }), 'Get-FgV2WidgetExport');
  const names = (cmdlet) => [...cmdlet.matchAll(/\.PARAMETER (\w+)/g)].map((match) => match[1]);
  const shared = ['Header', 'TimeoutSeconds', 'MaxRetries', 'Connection'];
  assert.deepEqual(names(list([])), ['Limit', 'Cursor', 'First', 'ByPage', ...shared]);
  const sort = { name: 'sort', in: 'query', style: 'form', explode: false, schema: { type: 'array', items: ref('Kind') } };
  assert.deepEqual(names(list([sort])), ['Sort', 'Limit', 'Cursor', 'First', 'ByPage', ...shared]);
});

test('a field: its parameter, its name on the wire, and how its value is read', () => {
  const create = part(emitted(), 'New-FgV2Widget');
  assert.match(create, /^ {8}\[Parameter\(Mandatory\)\] \[AllowNull\(\)\] \$Name,$/m);
  assert.match(create, /^ {8}\$DebugField,$/m);
  assert.match(create, /^ {8}\[object\[\]\] \$Tags,$/m);
  assert.match(create, /'name:string kind:string debug:string=DebugField kindId:integer tags:string'/);
  assert.match(create, /\.PARAMETER Name\n {4}Its name\./);
  // An open enum: any value can be given.
  assert.doesNotMatch(create, /ValidateSet/);
});

test('a field of an enum of whole numbers is sent as a number, and Tab completes it', () => {
  const files = emitted((d, s) => {
    s.Level = { type: 'integer', enum: [0, 1, 2] };
    s.WidgetCreate = object({ level: ref('Level'), kind: ref('Kind') }, ['level']);
  });
  const create = part(files, 'New-FgV2Widget');
  assert.match(create, /'level:integer kind:string'/);
  assert.match(create, /The field level: a whole number that Tab can complete\./);
  assert.match(create, /^ {4}New-FgV2Widget -Level 0$/m);
  assert.match(files.get('Completions.ps1'), /Level = @\('0', '1', '2'\)/);
});

test('every parameter has help: the text of the document, or what it takes', () => {
  const files = emitted();
  for (const [text] of files.get('Cmdlets.ps1').matchAll(/^function [\s\S]*?^\}$/gm)) {
    const block = text.slice(text.indexOf('    param(\n'), text.indexOf('\n    )\n'));
    const names = [...block.matchAll(/\$(\w+),?$/gm)].map((match) => match[1]);
    assert.ok(names.length);
    assert.deepEqual([...text.matchAll(/^ {4}\.PARAMETER (\w+)\n {4}\S/gm)].map((match) => match[1]), names);
  }
  const create = part(files, 'New-FgV2Widget');
  assert.match(create, /The field kindId: a whole number or \$null\./);
  assert.match(create, /The field tags: a list of values, each text\./);
  assert.match(create, /The field kind: text that Tab can complete\./);
});

test('a function with an id takes objects of its own kind from the pipeline', () => {
  const files = emitted();
  for (const name of ['Get-FgV2Widget', 'Update-FgV2Widget', 'Edit-FgV2Widget', 'Remove-FgV2Widget',
    'Invoke-FgV2WidgetSpinUp']) {
    const text = part(files, name);
    assert.match(text, /ValueFromPipelineByPropertyName.*\$Id,$/m);
    assert.match(text, /^ {4}process \{\n {8}Assert-FgPiped .* '\/widget-kinds'$/m);
  }
  assert.match(part(files, 'Remove-FgV2Widget'), /ValueFromPipelineByPropertyName\)\] \[Alias\('ETag'\)\] \$IfMatch,$/m);
  assert.doesNotMatch(part(files, 'New-FgV2Widget'), /Pipe/);
  assert.match(files.get('Rules.ps1'), /'\/widget-kinds' = 'Widget'/);
});

test('a part of one object is read and changed by functions that take its id', () => {
  const files = emitted((d, s) => {
    s.PartList = object({ parts: { type: 'array', items: text } }, ['parts']);
    s.PartChange = object({ code: text, size: { type: ['string', 'null'] } }, ['code', 'size']);
    d.paths['/widget-kinds/{id}/spare-parts'] = {
      get: { operationId: 'WidgetKind_GetSpareParts', parameters: [id], responses: { 200: answer('PartList') } },
      post: { operationId: 'WidgetKind_SetSparePart', parameters: [id], requestBody: body('PartChange'),
        responses: { 204: {} } },
    };
  });
  const read = part(files, 'Get-FgV2WidgetSpareParts');
  assert.match(read, /ValueFromPipelineByPropertyName.*\$Id,$/m);
  assert.match(read, /^ {8}Assert-FgPiped .* '\/widget-kinds'$/m);
  assert.match(read, /^ {8}Write-FgResource \$PSCmdlet \$PSBoundParameters 'GET' '\/widget-kinds\/\{id\}\/spare-parts'$/m);
  assert.match(read, /^ {4}Get-FgV2WidgetSpareParts -Id 1$/m);
  assert.doesNotMatch(read, /ShouldProcess/);
  const change = part(files, 'Invoke-FgV2WidgetSetSparePart');
  assert.match(change, /SupportsShouldProcess/);
  assert.match(change, /^ {8}\[Parameter\(Mandatory\)\] \[AllowNull\(\)\] \$Size,$/m);
  assert.match(change, /'code:string size:string'/);
  // The document lists no Idempotency-Key there.
  assert.doesNotMatch(change, /\$IdempotencyKey/);
  assert.match(files.get('Rules.ps1'), /'\/widget-kinds\/\{id\}\/spare-parts' = 'PartList'/);
  for (const name of ['Get-FgV2WidgetSpareParts', 'Invoke-FgV2WidgetSetSparePart']) {
    assert.ok(files.get('../FogSdk.V2.psd1').includes(`'${name}'`), name);
  }
});

test('two functions whose names differ only in case fail', () => {
  const named = (operationId) => (d, s) => {
    s.WidgetSparePart = object({ id: { type: 'integer' } });
    s.SparePartList = object({ data: { type: 'array', items: ref('WidgetSparePart') }, page: ref('Page') });
    d.paths['/spare-parts'] = { get: { operationId: 'SparePart_List', parameters: [cursor],
      responses: { 200: answer('SparePartList') } } };
    d.paths['/widget-kinds/{id}/parts'] = { get: { operationId, parameters: [id], responses: { 200: answer('Widget') } } };
  };
  emitted(named('WidgetKind_GetParts'));
  fails(named('WidgetKind_GetSparepart'), /two functions Get-FgV2WidgetSparePart/i);
  // One that the core writes by hand.
  fails((d, s) => {
    s.ConNection = s.Widget;
    delete s.Widget;
    s.WidgetList.properties.data.items = ref('ConNection');
    for (const item of Object.values(d.paths)) {
      for (const { responses } of Object.values(item)) {
        for (const [status, { content }] of Object.entries(responses)) {
          if (content?.['application/json'].schema.$ref.endsWith('/Widget')) responses[status] = answer('ConNection');
        }
      }
    }
  }, /two functions Get-FgV2ConNection/);
});

test('what changes something asks, and a delete has a high impact', () => {
  const files = emitted();
  for (const name of ['New-FgV2Widget', 'Edit-FgV2Widget', 'Invoke-FgV2WidgetSpinUp']) {
    assert.match(part(files, name), /SupportsShouldProcess\)\]/);
  }
  assert.match(part(files, 'Remove-FgV2Widget'), /SupportsShouldProcess, ConfirmImpact = 'High'/);
  assert.doesNotMatch(part(files, 'Get-FgV2Widget'), /ShouldProcess/);
});

test('the text of the document cannot end the help, and values are quoted', () => {
  const files = emitted();
  assert.match(part(files, 'Get-FgV2Widget'), /Lists # > them\./);
  assert.match(files.get('Completions.ps1'), /Kind = @\('a', 'b''c'\)/);
});

test('a paged list of one object takes its id, also from a piped object', () => {
  const files = emitted((d, s) => {
    s.LogFile = object({ path: text }, ['path']);
    s.LogFileList = object({ data: { type: 'array', items: ref('LogFile') }, page: ref('Page') });
    d.paths['/widget-kinds/{id}/log-files'] = { get: { operationId: 'WidgetKind_ListLogFiles', parameters: [id, cursor],
      responses: { 200: answer('LogFileList') } } };
  });
  const list = part(files, 'Get-FgV2LogFile');
  assert.match(list, /\[Parameter\(Mandatory, Position = 0, ValueFromPipelineByPropertyName\)\] \[AllowNull\(\)\] \$Id,/);
  assert.match(list, /\.PARAMETER Id\n {4}The id of the Widget\./);
  assert.match(list, /\[Parameter\(ParameterSetName = 'List'\)\] \$First/);
  // A piped object must be what the list belongs to, not one of its rows.
  assert.match(list, /Assert-FgPiped .* '\/widget-kinds'\n/);
  assert.match(list, /Read-FgResource \$PSCmdlet \$PSBoundParameters '\/widget-kinds\/\{id\}\/log-files'\n/);
  assert.match(files.get('Rules.ps1'), /'\/widget-kinds\/\{id\}\/log-files' = 'LogFile'/);
});

test('what PowerShell cannot take fails', () => {
  fails((d, s) => { s.WidgetCreate.properties.kind_id = text; }, /two parameters KindId/);
  fails((d, s) => { s.WidgetCreate.properties.name.description = 'caf\u00e9'; }, /not ASCII/);
});

test('rules come from the configuration', () => {
  assert.match(emitted().get('Rules.ps1'), /maxRetries = 2$/m);
  const changed = structuredClone(config);
  changed.rules.retry.maxRetries = 7;
  assert.match(ps.emit(read(probe(), changed)).get('Rules.ps1'), /maxRetries = 7$/m);
});

test('the committed output matches the pinned document, and two runs give the same bytes', async () => {
  const document = await json('../../../openapi/fog-v2.json');
  const directory = fileURLToPath(new URL('../../../../pwsh-v2/generated/', import.meta.url));
  assert.deepEqual(await generate({ document, config, directory, emitter: ps, check: true }), []);
  assert.deepEqual([...ps.emit(read(document, config))], [...ps.emit(read(document, config))]);
});
