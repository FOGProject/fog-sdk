// MIT License
// Copyright (c) 2026 FOG Project

import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { cp, mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import * as ts from '../emit-ts.mjs';
import { emitters, generate } from '../generate.mjs';
import { read } from '../reader.mjs';

const config = JSON.parse(await readFile(new URL('../../v2.config.json', import.meta.url), 'utf8'));
const ref = (name) => ({ $ref: `#/components/schemas/${name}` });
const json = (name) => ({ content: { 'application/json': { schema: ref(name) } } });
const body = (name) => ({ required: true, ...json(name) });
const failure = { content: { 'application/problem+json': { schema: ref('Problem') } } };
const id = { $ref: '#/components/parameters/Id' };
const cursor = { $ref: '#/components/parameters/Cursor' };
const once = { $ref: '#/components/parameters/Key' };
const match = { $ref: '#/components/parameters/Match' };
const object = (properties, required) => ({ type: 'object', properties, ...(required ? { required } : {}) });

const probe = () => structuredClone({
  openapi: '3.1.0',
  info: { title: 'Probe', 'x-fog-stability': 'preview' },
  servers: [{ url: '/fog/api/v2' }],
  security: [{ bearerAuth: [] }],
  paths: {
    '/widgets': {
      get: { operationId: 'Widget_List', parameters: [cursor], responses: { 200: json('WidgetList'), 401: failure } },
      post: { operationId: 'Widget_Create', parameters: [once], requestBody: body('WidgetCreate'), responses: { 201: json('Widget') } },
    },
    '/widgets/{id}': {
      get: { operationId: 'Widget_Get', parameters: [id], responses: { 200: json('Widget'), 304: {} } },
      patch: { operationId: 'Widget_Patch', parameters: [id, match], requestBody: body('WidgetPatch'),
        responses: { 200: json('Widget') } },
    },
    '/widgets/{id}/actions/spin': {
      post: { operationId: 'Widget_Spin', parameters: [id, once], responses: { 204: {} } },
    },
  },
  components: {
    parameters: {
      Id: { name: 'id', in: 'path', schema: { type: 'integer' } },
      Cursor: { name: 'cursor', in: 'query', schema: { type: 'string' } },
      Key: { name: 'Idempotency-Key', in: 'header', schema: { type: 'string' } },
      Match: { name: 'If-Match', in: 'header', schema: { type: 'string' } },
    },
    securitySchemes: { bearerAuth: { type: 'http', scheme: 'bearer' } },
    schemas: {
      Problem: object({ code: ref('ProblemCode') }),
      ProblemCode: { type: 'string', enum: ['auth.token_expired', 'auth.token_revoked', 'auth.token_invalid',
        'idempotency.in_progress', 'rate_limit.auth_failures', 'route.not_found'] },
      Page: object({ total: { type: 'integer' }, nextCursor: { type: ['string', 'null'] },
        prevCursor: { type: ['string', 'null'] } }),
      Widget: object({ id: { type: 'integer', readOnly: true }, name: { type: 'string' } }, ['id']),
      WidgetCreate: object({ name: { type: 'string' } }),
      WidgetPatch: object({ id: { type: 'integer' }, name: { type: 'string' } }),
      WidgetList: object({ data: { type: 'array', items: ref('Widget') }, page: ref('Page') }),
    },
  },
});

const broken = (change) => {
  const document = probe();
  change(document, document.paths, document.components.schemas);
  return () => read(document, config);
};
const fails = (change, where, what) =>
  assert.throws(broken(change), (error) => error.name === 'ReadError' && error.where.includes(where) &&
    what.test(error.message), `${where} ${what}`);

test('the probe reads: operations, read-only fields and writable fields', () => {
  const [widgets] = read(probe(), config).resources;
  assert.deepEqual(widgets.operations.map((op) => [op.kind, op.name]),
    [['list', 'list'], ['create', 'create'], ['get', 'get'], ['patch', 'patch'], ['action', 'Spin']]);
  assert.deepEqual(widgets.writable, ['name']);
  const files = ts.emit(read(probe(), config));
  assert.match(files.get('resources.ts'), /spin\(id: number, options\?/);
  assert.match(files.get('types.ts'), /export interface WidgetPatch \{\n {2}name\?: string;\n\}/);
});

test('all clients generate the nested profile and revision IDs without losing the owner ID', () => {
  const document = probe();
  document.components.parameters.ProfileId = { name: 'profileId', in: 'path', required: true, schema: { type: 'integer' } };
  document.components.parameters.RevisionId = { name: 'revisionId', in: 'path', required: true, schema: { type: 'integer' } };
  const profile = { $ref: '#/components/parameters/ProfileId' };
  const revision = { $ref: '#/components/parameters/RevisionId' };
  const path = '/widgets/{id}/bios-profiles/{profileId}/revisions/{revisionId}';
  document.paths[path] = {
    get: { operationId: 'Widget_GetBiosProfileRevision', parameters: [id, profile, revision], responses: { 200: json('Widget') } },
  };
  document.paths['/widgets/{id}/bios-profiles/{profileId}'] = {
    delete: { operationId: 'Widget_DeleteBiosProfile', parameters: [id, profile], responses: { 204: {} } },
  };
  const model = read(document, config);
  const nested = model.resources[0].operations.find((operation) => operation.path === path);
  assert.deepEqual(nested.pathParameters, ['profileId', 'revisionId']);
  const text = (language) => [...emitters[language].emit(model).values()].join('\n');
  assert.match(text('ts'), /getBiosProfileRevision\(id: number, profileId: number, revisionId: number/);
  assert.match(text('py'), /self\._at\(id, ["']\/bios-profiles\/\{profileId\}\/revisions\/\{revisionId\}["'], profileId=profile_id, revisionId=revision_id\)/);
  assert.match(text('ps'), /-ProfileId 1 -RevisionId 1/);
  assert.match(text('ps'), /'DELETE' '\/widgets\/\{id\}\/bios-profiles\/\{profileId\}'/);
  document.paths[path].get.parameters.pop();
  assert.throws(() => read(document, config), /id parameters do not match the path/);
});

const filtered = (document, property) => {
  document.components.schemas.TextOperators = object({ like: { type: 'string' } });
  document.components.schemas.TextFilter = { oneOf: [{ type: 'string' }, ref('TextOperators')] };
  document.paths['/widgets'].get.parameters = [cursor, {
    name: 'filter', in: 'query', style: 'deepObject', explode: true,
    schema: { type: 'object', properties: { name: property } },
  }];
};

test('a filter field is a named filter schema', () => {
  const document = probe();
  filtered(document, ref('TextFilter'));
  const types = ts.emit(read(document, config)).get('types.ts');
  assert.match(types, /name\?: TextFilter;/);
  assert.match(types, /export type TextFilter = string \| TextOperators;/);
  fails((d) => filtered(d, { oneOf: [{ type: 'string' }, { type: 'object' }] }), 'properties/name', /must be a \$ref/);
  fails((d) => filtered(d, ref('Widget')), 'properties/name', /not a filter value schema/);
  fails((d, p, s) => { filtered(d, ref('TextFilter')); s.TextFilter.oneOf[1] = { type: 'object' }; },
    'TextFilter/oneOf', /operator object/);
});

test('an inline request or response body fails', () => {
  fails((d, p) => { p['/widgets'].post.requestBody = { required: true, content: { 'application/json': { schema: object({}) } } }; },
    '/widgets/post/requestBody', /inline body/);
  fails((d, p) => { p['/widgets/{id}'].get.responses[200].content['application/json'].schema = { type: 'object' }; },
    'responses/200', /inline body/);
});

test('a missing, repeated or malformed operationId fails', () => {
  fails((d, p) => { delete p['/widgets'].get.operationId; }, '/widgets/get', /missing operationId/);
  fails((d, p) => { p['/widgets'].post.operationId = 'Widget_List'; }, '/widgets/post', /not unique/);
  fails((d, p) => { p['/widgets'].get.operationId = 'listWidgets'; }, 'operationId', /Group_Action/);
  fails((d, p) => { p['/widgets'].get.operationId = 'Widget_Index'; }, 'operationId', /expected Widget_List/);
});

test('an unknown operation shape fails', () => {
  fails((d, p) => { p['/widgets'].delete = { operationId: 'Widget_Wipe', responses: { 204: {} } }; },
    '/widgets/delete', /unknown operation shape/);
  fails((d, p) => { p['/widgets/{id}/a/b/c'] = { post: { operationId: 'Widget_Deep', responses: { 204: {} } } }; },
    '/widgets/{id}/a/b/c', /unknown operation shape/);
  fails((d, p) => { p['/widgets'].head = {}; }, '/widgets/head', /unknown path item key/);
  fails((d, p) => { p['/widgets'].get['x-speakeasy-pagination'] = {}; }, 'x-speakeasy', /unknown operation key/);
});

// A part of one object: read as a whole, and changed by a POST that answers nothing.
const parted = (d, p, s) => {
  s.Part = object({ code: { type: 'string', format: 'uuid' } }, ['code']);
  s.PartList = object({ parts: { type: 'array', items: ref('Part') } }, ['parts']);
  s.PartChange = object({ code: { type: 'string', format: 'uuid' }, size: { type: ['string', 'null'] } }, ['code', 'size']);
  p['/widgets/{id}/parts'] = {
    get: { operationId: 'Widget_GetParts', parameters: [id], responses: { 200: json('PartList'), 404: failure } },
    post: { operationId: 'Widget_SetPart', parameters: [id], requestBody: body('PartChange'), responses: { 204: {} } },
  };
};

test('a part of one object is read and changed by methods of its resource', () => {
  const model = broken(parted)();
  const [widgets] = model.resources;
  assert.equal(model.resources.length, 1);
  assert.equal(widgets.noun, 'Widget');
  assert.deepEqual(widgets.operations.slice(-2).map((op) =>
    [op.kind, op.name, op.method, op.subPath, op.hasId, op.requestSchema, op.responseSchema]), [
    ['read', 'GetParts', 'GET', '/{id}/parts', true, null, 'PartList'],
    ['action', 'SetPart', 'POST', '/{id}/parts', true, 'PartChange', null],
  ]);
  // The document lists no Idempotency-Key there, so the clients send none.
  assert.deepEqual(model.posts.keyless, ['/widgets/{id}/parts']);
  const resources = ts.emit(model).get('resources.ts');
  assert.match(resources, /^ {2}getParts\(id: number, options\?: CallOptions\): Promise<Result<PartList>>;$/m);
  assert.match(resources,
    /^ {2}setPart\(id: number, body: PartChange, options\?: CallOptions & PostOptions\): Promise<Result<void>>;$/m);
  assert.match(resources, /^ {6}getParts: \{ kind: 'read', method: 'GET', path: '\/\{id\}\/parts', id: true \},$/m);
});

test('another shape on a part of one object fails', () => {
  const changed = (change) => (d, p, s) => { parted(d, p, s); change(p['/widgets/{id}/parts'], p, s); };
  const where = '/widgets/{id}/parts';
  // An answer in pages makes it a list, and a list takes a cursor.
  fails(changed((item) => { item.get.responses[200] = json('WidgetList'); }), `${where}/get/parameters`, /query cursor/);
  for (const method of ['patch', 'delete']) {
    fails(changed((item) => { item[method] = { ...item.post, operationId: 'Widget_Other' }; }),
      `${where}/${method}`, /unknown operation shape/);
  }
  for (const path of [`${where}/all`, `${where}/{id}`, '/widgets/{id}/actions/spin']) {
    fails(changed((item, p) => { p[path] = { get: { ...item.get, operationId: 'Widget_Other' } }; }),
      `${path}/get`, /unknown operation shape/);
  }
  fails(changed((item) => { item.get.parameters = [id, cursor]; }), `${where}/get/parameters`, /do not handle/);
  fails(changed((item) => { item.get.parameters = []; }), `${where}/get`, /id parameter/);
  fails(changed((item) => { item.get.responses = { 204: {} }; }), `${where}/get`, /no response body/);
});

// A part of one object that a PUT replaces, with a version of its own or without.
const replaced = (parameters, responses) => (d, p, s) => {
  s.PartSet = object({ size: { type: 'integer' } }, ['size']);
  p['/widgets/{id}/part-set'] = {
    put: { operationId: 'Widget_ReplacePartSet', parameters, requestBody: body('PartSet'), responses },
  };
};

test('a PUT of a part of one object is a method of its resource, with If-Match when it has one', () => {
  const guarded = broken(replaced([id, match], { 200: json('Widget') }))();
  const operation = guarded.resources[0].operations.at(-1);
  assert.deepEqual([operation.kind, operation.name, operation.method, operation.subPath, operation.ifMatch],
    ['action', 'ReplacePartSet', 'PUT', '/{id}/part-set', true]);
  assert.match(emitters.ts.emit(guarded).get('resources.ts'),
    /^ {2}replacePartSet\(id: number, body: PartSet, options\?: MatchOptions\): Promise<Result<Widget>>;$/m);
  const py = emitters.py.emit(guarded).get('resources.py');
  assert.match(py, /def replace_part_set\([^)]*if_match: str \| None = None,/);
  assert.match(py, /"PUT",\n *self\._at\(id, "\/part-set"\),\n *body,\n *if_match=if_match,/);
  const ps = emitters.ps.emit(guarded).get('Cmdlets.ps1');
  const own = ps.slice(ps.indexOf('function Invoke-FgV2WidgetReplacePartSet'));
  // No ETag alias and no binding by name: a piped widget must not give its own.
  assert.match(own, /^ {8}\$IfMatch,$/m);

  const plain = broken(replaced([id], { 204: {} }))();
  assert.match(emitters.ts.emit(plain).get('resources.ts'),
    /^ {2}replacePartSet\(id: number, body: PartSet, options\?: CallOptions\): Promise<Result<void>>;$/m);
  assert.doesNotMatch(emitters.py.emit(plain).get('resources.py'), /def replace_part_set\([^)]*if_match/);

  const where = '/widgets/{id}/part-set/put';
  fails(replaced([id, once], { 204: {} }), `${where}/parameters`, /do not handle/);
  fails((d, p, s) => { replaced([id], { 204: {} })(d, p, s); delete p['/widgets/{id}/part-set'].put.requestBody; },
    where, /without a body/);
  fails((d, p, s) => { replaced([id], { 204: {} })(d, p, s); p['/widgets/{id}/part-set'].put.requestBody.required = false; },
    `${where}/requestBody`, /optional request body/);
});

const confirmed = (name) => (d, p) => {
  d.components.parameters.Confirm = { name, in: 'header', schema: { type: 'string' } };
  p['/widgets/{id}/actions/spin'].post.parameters = [id, once, { $ref: '#/components/parameters/Confirm' }];
};

test('FOG-Task-Confirmation on an action is an option of each client', () => {
  const model = broken(confirmed('FOG-Task-Confirmation'))();
  assert.equal(model.resources[0].operations.at(-1).taskConfirmation, true);
  assert.match(emitters.ts.emit(model).get('resources.ts'),
    /spin\(id: number, options\?: ConfirmOptions & PostOptions\)/);
  assert.match(emitters.py.emit(model).get('resources.py'),
    /def spin\([^)]*task_confirmation: str \| None = None,[^]*?task_confirmation=task_confirmation,/);
  const ps = emitters.ps.emit(model).get('Cmdlets.ps1');
  assert.match(ps.slice(ps.indexOf('function Invoke-FgV2WidgetSpin')), /^ {8}\$TaskConfirmation,$/m);
  // An action without it offers none.
  assert.doesNotMatch(emitters.py.emit(broken(() => {})()).get('resources.py'), /task_confirmation/);
});

test('a header the clients do not know fails, and FOG-Task-Confirmation off an action', () => {
  fails(confirmed('FOG-Other'), '#/components/parameters/Confirm', /unknown parameter header FOG-Other/);
  fails((d, p, s) => {
    confirmed('FOG-Task-Confirmation')(d, p, s);
    p['/widgets/{id}'].patch.parameters = [id, match, { $ref: '#/components/parameters/Confirm' }];
  }, '/widgets/{id}/patch/parameters', /do not handle the parameter header FOG-Task-Confirmation/);
});

// A list that belongs to one object, of rows with no id.
const listed = (d, p, s) => {
  s.LogFile = object({ path: { type: 'string' }, name: { type: 'string' } }, ['path']);
  s.LogFileList = object({ data: { type: 'array', items: ref('LogFile') }, page: ref('Page') });
  s.LogFileField = { type: 'string', enum: ['path', 'name'] };
  p['/widgets/{id}/log-files'] = {
    get: { operationId: 'Widget_ListLogFiles', responses: { 200: json('LogFileList') }, parameters: [id, cursor,
      { name: 'fields', in: 'query', style: 'form', explode: false, schema: { type: 'array', items: ref('LogFileField') } }] },
  };
};

test('a paged list of one object is a resource with a list that takes the id', () => {
  const model = broken(listed)();
  const [, logs] = model.resources;
  assert.equal(model.resources.length, 2);
  assert.deepEqual([logs.path, logs.accessor, logs.noun], ['/widgets/{id}/log-files', 'widgets/log-files', 'LogFile']);
  assert.deepEqual(logs.operations.map((op) => [op.kind, op.name, op.subPath, op.hasId, op.itemSchema]),
    [['list', 'list', '', true, 'LogFile']]);
  const resources = ts.emit(model).get('resources.ts');
  assert.match(resources, /^ {2}readonly widgetsLogFiles: WidgetsLogFilesResource;$/m);
  // With `fields`, what the schema requires is there.
  assert.match(resources, /^ {2}list: ListOfOneMethods<LogFile, never, LogFileField, never, 'path'>\['list'\];$/m);
  assert.match(resources, /^ {4}path: '\/widgets\/\{id\}\/log-files',\n {4}operations: \{\n {6}list: \{ kind: 'list', method: 'GET', path: '', id: true \},$/m);
});

test('a list of one object with another name, or with no id parameter, fails', () => {
  const changed = (change) => (d, p, s) => { listed(d, p, s); change(p['/widgets/{id}/log-files'].get); };
  fails(changed((get) => { get.operationId = 'Widget_GetLogFiles'; }), '/widgets/{id}/log-files/get/operationId',
    /expected Widget_ListLogFiles/);
  fails(changed((get) => { get.operationId = 'Gadget_ListLogFiles'; }), '/widgets/{id}/log-files/get/operationId',
    /group Gadget differs from Widget/);
  fails(changed((get) => { get.parameters = [cursor]; }), '/widgets/{id}/log-files/get', /id parameter/);
});

test('a read or an action with the name of a method that the clients add fails', () => {
  fails((d, p) => { p['/widgets/{id}/actions/spin'].post.operationId = 'Widget_Modify'; },
    '/actions/spin/post', /the clients add a method Modify/);
  fails((d, p, s) => { parted(d, p, s); p['/widgets/{id}/parts'].get.operationId = 'Widget_Modify'; },
    '/parts/get', /the clients add a method Modify/);
});

test('a name clash after casing fails', () => {
  fails((d, p, s) => { s.widget_create = object({}); }, 'schemas/widget_create', /clashes/);
  fails((d, p) => {
    p['/widget-s'] = { get: { operationId: 'Other_Read', responses: { 200: json('Widget') } } };
  }, '/widget-s', /clashes/);
  fails((d, p) => {
    p['/widgets/{id}/spin'] = { post: { operationId: 'Widget_SPIN', parameters: [id, once], responses: { 204: {} } } };
  }, '/spin', /clashes/);
});

test('an unknown schema, parameter, content type or status fails', () => {
  fails((d, p, s) => { s.Widget.properties.name = { oneOf: [] }; }, 'properties/name/oneOf', /unknown schema keyword/);
  fails((d, p, s) => { s.Widget.properties.name = object({}); }, 'properties/name', /inline object/);
  fails((d, p, s) => { s.Widget.properties.name = { type: 'string', enum: ['a'] }; }, 'properties/name', /inline enum/);
  fails((d, p, s) => { s.Widget.allOf = []; }, 'Widget/allOf', /unknown schema keyword/);
  fails((d, p) => { p['/widgets'].get.parameters = [{ name: 'q', in: 'query' }]; }, 'parameters/0', /unknown parameter/);
  fails((d, p) => { p['/widgets'].get.responses[100] = {}; }, 'responses/100', /unknown status/);
  fails((d, p) => {
    p['/widgets'].get.responses[401] = { content: { 'application/json': { schema: ref('Problem') } } };
  }, 'responses/401', /problem\+json/);
  fails((d, p) => { p['/widgets'].post.requestBody = { required: true, content: { 'text/plain': {} } }; },
    'requestBody', /unknown content type/);
});

test('the size limits of a list change nothing in the generated code', () => {
  const list = (limits) => broken((d, p, s) => {
    s.Widget.properties.parts = { type: 'array', items: { type: 'integer' }, ...limits };
  })();
  assert.deepEqual(list({ minItems: 1, maxItems: 3 }), list({}));
});

test('a list that can be null keeps the type of its entries', () => {
  const list = (schema) => broken((d, p, s) => { s.Widget.properties.parts = schema; });
  const model = JSON.stringify(list({ type: ['array', 'null'], items: ref('Page') })());
  assert.ok(model.includes('{"kind":"union","of":[{"kind":"array","items":{"kind":"ref","name":"Page"}},'), model);
  assert.throws(list({ type: ['array', 'null'] }), /array without items/);
});

test('an unknown key or nullable on an enum schema fails', () => {
  const kind = (extra) => (d, p, s) => { s.Kind = { type: 'string', enum: ['a'], ...extra }; };
  fails(kind({ nullable: true }), 'Kind/nullable', /unknown enum keyword/);
  fails(kind({ 'x-enum-names': ['A'] }), 'Kind/x-enum-names', /unknown enum keyword/);
  fails(kind({ format: 'int32' }), 'Kind/format', /unknown integer format/);
});

test('the size of an integer and the length of a cursor change no client code', () => {
  const written = (sized) => {
    const model = broken((d, p, s) => {
      s.Kind = { type: 'integer', enum: [0, 1], ...(sized && { format: 'int32' }) };
      if (sized) {
        d.components.parameters.Id.schema.format = 'int64';
        d.components.parameters.Cursor.schema.maxLength = 4118;
      }
    })();
    return Object.values(emitters).map((emitter) => [...emitter.emit(model)]);
  };
  assert.deepEqual(written(true), written(false));
});

test('typed additionalProperties fails', () => {
  fails((d, p, s) => { s.Widget.additionalProperties = { type: 'string' }; }, 'Widget/additionalProperties', /only false/);
  fails((d, p, s) => { s.Widget.additionalProperties = true; }, 'Widget/additionalProperties', /only false/);
});

test('security, servers or another top-level key in another shape fails', () => {
  fails((d) => { delete d.security; }, '#/security', /expected a list/);
  fails((d) => { d.security = []; }, '#/security', /expected a list/);
  fails((d) => { d.security = [{}]; }, '#/security/0', /Bearer/);
  fails((d) => { d.security = [{ bearerAuth: ['admin'] }]; }, '#/security/0', /Bearer/);
  fails((d) => { d.components.securitySchemes.bearerAuth = { type: 'apiKey' }; }, '#/security/0', /Bearer/);
  fails((d) => { delete d.servers; }, '#/servers', /one server/);
  fails((d) => { d.servers.push({ url: '/other/api/v2' }); }, '#/servers', /one server/);
  fails((d) => { d.servers = [{ url: '/fog/api/v3' }]; }, '#/servers', /one server/);
  fails((d) => { d.servers[0].variables = {}; }, '#/servers', /one server/);
  fails((d) => { d.jsonSchemaDialect = 'x'; }, '#/jsonSchemaDialect', /unknown top-level/);
});

// The scopes a client credentials token needs, as FOG lists them on each operation.
const scoped = (security) => (d, p) => {
  d.components.securitySchemes.clientCredentials = { type: 'oauth2',
    flows: { clientCredentials: { tokenUrl: '/token', scopes: { 'host.view': 'See hosts.', 'host.*': 'All.' } } } };
  p['/widgets'].get.security = security;
};

test('the security of an operation is a Bearer token, or client credentials with scopes the document names', () => {
  for (const security of [
    [{ bearerAuth: [] }, { clientCredentials: ['host.view', 'host.*'] }],
    [{ bearerAuth: [] }, { clientCredentials: [] }],
    [{ bearerAuth: [] }],
  ]) {
    assert.deepEqual(read((() => { const d = probe(); scoped(security)(d, d.paths); return d; })(), config).resources,
      read(probe(), config).resources);
  }
  fails(scoped([]), '/widgets/get/security', /expected a list/);
  fails(scoped([{}]), '/widgets/get/security/0', /Bearer/);
  fails(scoped([{ other: [] }]), '/widgets/get/security/0', /Bearer/);
  fails(scoped([{ bearerAuth: ['host.view'] }]), '/widgets/get/security/0', /scope/);
  fails(scoped([{ bearerAuth: [] }, { clientCredentials: ['host.veiw'] }]), '/widgets/get/security/1', /scope/);
  fails(scoped([{ bearerAuth: [], clientCredentials: [] }]), '/widgets/get/security/0', /Bearer/);
  // Every operation has its own list, so scopes at the top are still not understood.
  fails((d, p) => { scoped([{ bearerAuth: [] }])(d, p); d.security = [{ clientCredentials: ['host.view'] }]; },
    '#/security/0', /scope/);
});

test('an enum of whole numbers is understood in an answer and in a request body, not in a query', () => {
  const version = { type: 'integer', enum: [1, 2] };
  const document = probe();
  document.components.schemas.Version = version;
  document.components.schemas.Widget.properties.version = ref('Version');
  document.components.schemas.WidgetCreate.properties.version = ref('Version');
  const model = read(document, config);
  assert.match(ts.emit(model).get('types.ts'), /^export type Version =\n {2}\| 1\n {2}\| 2\n {2}\| \(number & \{\}\);$/m);
  assert.match(ts.emit(model).get('types.ts'), /export interface WidgetCreate \{[^}]*version\?: Version;/);
  assert.match(emitters.py.emit(model).get('types.py'), /^Version: TypeAlias = Literal\[1, 2\] \| int$/m);
  const kind = (schema) => (d, p, s) => { s.Kind = schema; };
  fails(kind({ type: 'integer', enum: ['1'] }), 'schemas/Kind', /only a string or an integer enum/);
  fails(kind({ type: 'integer', enum: [1.5] }), 'schemas/Kind', /only a string or an integer enum/);
  fails(kind({ type: 'string', enum: [1] }), 'schemas/Kind', /only a string or an integer enum/);
  fails(kind({ type: 'number', enum: [1] }), 'schemas/Kind', /only a string or an integer enum/);
  for (const name of ['fields', 'sort']) {
    fails((d, p, s) => {
      s.Version = version;
      p['/widgets'].get.parameters = [cursor, { name, in: 'query', style: 'form', explode: false,
        schema: { type: 'array', items: ref('Version') } }];
    }, 'schemas/Version', /in a query/);
  }
  fails((d, p, s) => {
    filtered(d, ref('TextFilter'));
    s.Version = version;
    s.TextOperators.properties.eq = ref('Version');
  }, 'schemas/Version', /in a query/);
});

const exported = (d, p, s) => {
  s.WidgetExport = object({ serverId: { type: 'string' }, ...s.WidgetList.properties });
  p['/remote-export/widgets'] = { get: { operationId: 'Widget_PeerExport', parameters: [cursor],
    responses: { 200: json('WidgetExport') } } };
  p['/remote-export/gadgets'] = { get: { operationId: 'Gadget_PeerExport', parameters: [cursor],
    responses: { 200: json('WidgetExport') } } };
};

test('each remote export is a resource with a list', () => {
  const document = probe();
  exported(document, document.paths, document.components.schemas);
  const model = read(document, config);
  assert.deepEqual(model.resources.slice(1).map((one) => [one.path, one.noun, one.operations.map((op) => op.name)]),
    [['/remote-export/widgets', 'Widget', ['list']], ['/remote-export/gadgets', 'Widget', ['list']]]);
  assert.match(ts.emit(model).get('resources.ts'), /^ {2}readonly remoteExportWidgets: RemoteExportWidgetsResource;$/m);
  assert.match(emitters.py.emit(model).get('resources.py'), /^ {4}remote_export_widgets: RemoteExportWidgetsResource$/m);

  const changed = (change) => (d, p, s) => { exported(d, p, s); change(p['/remote-export/widgets'], p); };
  fails(changed((item) => { item.get.operationId = 'Widget_Export'; }), 'operationId', /expected Widget_PeerExport/);
  // An answer that is no page, another method, and a deeper path.
  fails(changed((item) => { item.get.responses[200] = json('Widget'); }), '/remote-export/widgets/get', /unknown operation shape/);
  fails(changed((item) => { item.post = { ...item.get, operationId: 'Widget_Import' }; }),
    '/remote-export/widgets/post', /unknown operation shape/);
  fails(changed((item, p) => { p['/remote-export/widgets/all'] = { get: { ...item.get, operationId: 'All_PeerExport' } }; }),
    '/remote-export/widgets/all/get', /unknown operation shape/);
});

test('an object can be sent and answered when each of its fields is always there', () => {
  const part = (properties, required) => (d, p, s) => {
    s.Part = object(properties, required);
    s.Widget.properties.part = ref('Part');
    s.WidgetCreate.properties.part = ref('Part');
  };
  broken(part({ a: { type: 'string' }, b: { type: 'string' } }, ['a', 'b']))();
  fails(part({ a: { type: 'string' }, b: { type: 'string' } }, ['a']), 'schemas/Part', /in a request and in an answer/);
  fails(part({ a: { type: 'string', readOnly: true } }, ['a']), 'schemas/Part', /in a request and in an answer/);
  fails(part({ a: { type: 'string', writeOnly: true } }, ['a']), 'schemas/Part', /in a request and in an answer/);
  fails(part({}), 'schemas/Part', /in a request and in an answer/);
  // A request body loses its read-only fields. The answer has them.
  fails((d, p, s) => {
    s.WidgetCreate = object({ name: { type: 'string' }, serial: { type: 'string', readOnly: true } }, ['name', 'serial']);
    p['/widgets/{id}/actions/spin'].post.responses = { 200: json('WidgetCreate') };
  }, 'schemas/WidgetCreate', /in a request and in an answer/);
});

test('what only another FOG server asks for is left out, and only when the config names it', () => {
  const document = probe();
  exported(document, document.paths, document.components.schemas);
  const plain = JSON.stringify(read(document, config));
  const { schemas } = document.components;
  const { get } = document.paths['/remote-export/widgets'];
  schemas.OtherPage = object({ rows: { type: 'integer' } });
  schemas.WidgetAnswer = { oneOf: [ref('WidgetExport'), ref('OtherPage')] };
  get.parameters.push({ name: 'other', in: 'query', schema: { type: 'integer' } });
  get.responses[200] = json('WidgetAnswer');
  schemas.WidgetExport.properties.extra = ref('OtherPage');
  const named = { parameter: 'other', answer: 'WidgetExport', properties: ['WidgetExport.extra'],
    schemas: ['WidgetAnswer', 'OtherPage'] };
  const without = (change, source = document, more = []) =>
    read(source, { ...config, serverOnly: { '/remote-export/widgets': [{ ...named, ...change }, ...more] } });
  assert.equal(JSON.stringify(without({})), plain);
  // The frozen document has anyOf: both pages can be open.
  const open = structuredClone(document);
  open.components.schemas.WidgetAnswer = { anyOf: schemas.WidgetAnswer.oneOf };
  assert.equal(JSON.stringify(without({}, open)), plain);
  assert.throws(() => read(document, config), /oneOf/);
  assert.throws(() => without({ parameter: 'more' }), /oneOf/);
  // A second parameter of the same path has an entry of its own.
  const two = structuredClone(document);
  two.paths['/remote-export/widgets'].get.parameters.push({ name: 'third', in: 'query', schema: { type: 'integer' } });
  two.components.schemas.Third = object({ rows: { type: 'integer' } });
  two.components.schemas.WidgetExport.properties.third = ref('Third');
  const third = { parameter: 'third', properties: ['WidgetExport.third'], schemas: ['Third'] };
  assert.equal(JSON.stringify(without({}, two, [third])), plain);
  assert.throws(() => without({}, two), /third|unknown|parameter/);
  // What the config names must still be true.
  assert.throws(() => without({ answer: 'Widget' }), /not one of the answers/);
  assert.throws(() => without({ properties: ['WidgetExport.gone'] }), /no property gone/);
  assert.throws(() => without({ schemas: ['Gone'] }), /no such schema/);
  const always = structuredClone(document);
  always.components.schemas.WidgetExport.required = ['extra'];
  assert.throws(() => without({}, always), /always sent/);
  const required = structuredClone(document);
  required.paths['/remote-export/widgets'].get.parameters.at(-1).required = true;
  assert.throws(() => without({}, required), /is required/);
});

test('an action with two answers gives one type that is either of them', () => {
  const spin = (answers) => (d, p) => {
    p['/widgets/{id}/actions/spin'].post.responses = answers;
  };
  const document = probe();
  spin({ 200: json('Widget'), 202: json('Page') })(document, document.paths);
  const model = read(document, config);
  assert.match(ts.emit(model).get('types.ts'), /export type WidgetSpinAnswer = Widget \| Page;/);
  assert.match(ts.emit(model).get('resources.ts'), /spin\([^)]*\): Promise<Result<WidgetSpinAnswer>>/);
  assert.match(emitters.py.emit(model).get('types.py'), /WidgetSpinAnswer: TypeAlias = .*Widget.*Page/);
  fails(spin({ 200: json('Widget'), 204: {} }), 'actions/spin', /beside one with no body/);
  // Only an action, and never one that answers a secret, marked or not.
  fails((d, p) => { p['/widgets'].get.responses = { 200: json('Page'), 202: json('Widget') }; },
    '/widgets/get', /two success answers/);
  fails((d, p, s) => {
    spin({ 200: json('Widget'), 202: json('Page') })(d, p);
    s.Page.properties.key = { type: 'string', format: 'password' };
  }, 'actions/spin', /and a secret/);
});

test('the tag of an object is not a field of a request body: If-Match carries it', () => {
  const document = probe();
  const { Widget, WidgetPatch } = document.components.schemas;
  Widget.properties.etag = { type: 'string', readOnly: true };
  WidgetPatch.properties.etag = { type: 'string' };
  const model = read(document, config);
  assert.deepEqual(model.resources[0].writable, ['name']);
  const types = ts.emit(model).get('types.ts');
  assert.match(types, /export interface Widget \{[^}]*etag: string;/);
  assert.doesNotMatch(types, /export interface WidgetPatch \{[^}]*etag/);
});

test('a document whose every POST takes a key gives an empty list', () => {
  const model = read(probe(), config);
  assert.deepEqual(model.posts.keyless, []);
  assert.match(ts.emit(model).get('rules.ts'), /^ {2}keyless: \[\],$/m);
  assert.match(emitters.py.emit(model).get('rules.py'), /^KEYLESS_POSTS: tuple\[str, \.\.\.\] = \(\)$/m);
  assert.match(emitters.ps.emit(model).get('Rules.ps1'), /^ {8}keyless = @\(\)$/m);
});

test('a changed schema on a shared parameter fails', () => {
  const Id = (change) => (d) => change(d.components.parameters.Id);
  fails(Id((p) => { p.schema = { type: 'string' }; }), 'parameters/Id/schema', /expected integer/);
  fails(Id((p) => { p.schema.format = 'uuid'; }), 'parameters/Id/schema/format', /unknown integer format/);
  fails(Id((p) => { p.style = 'matrix'; }), 'parameters/Id/style', /unknown parameter keyword/);
});

test('a free-form request body fails', () => {
  fails((d, p, s) => { s.WidgetPatch = { type: 'object' }; }, 'schemas/WidgetPatch', /named properties/);
});

test('a line break in an enum value or a property name fails', () => {
  for (const bad of ['a\nb', 'a\r', 'a\u2028b']) {
    fails((d, p, s) => { s.Kind = { type: 'string', enum: [bad] }; }, 'Kind/enum', /control character/);
    fails((d, p, s) => { s.Widget.properties[bad] = { type: 'string' }; }, 'Widget/properties', /control character/);
  }
});

const delivery = (d) => {
  const headers = ['X-FOG-Event', 'X-FOG-Delivery', 'X-FOG-Timestamp', 'X-FOG-Signature']
    .map((name) => ({ name, in: 'header' }));
  d.components.schemas.Event = object({ type: { type: 'string' }, data: { type: 'object' } }, ['type', 'data']);
  d.components.schemas.EventThing = object(
    { type: { type: 'string', const: 'thing.made' }, note: { type: 'string' } }, ['type']);
  d.webhooks = { 'thing.made': { post: { operationId: 'Webhook_OnThing', security: [], parameters: headers,
    requestBody: body('EventThing'), responses: {} } } };
};

test('webhooks give a type for each event, and one for any delivery', () => {
  const document = probe();
  delivery(document);
  const types = ts.emit(read(document, config)).get('types.ts');
  assert.match(types, /export type FogEvent = KnownFogEvent \| UnknownFogEvent;/);
  assert.match(types, /export type KnownFogEvent =\n {2}\| EventThing;/);
  // An event is not an object of a resource: an absent member stays optional.
  assert.match(types, /type: 'thing\.made';\n {2}note\?: string;/);
  assert.match(types, /data: Record<string, unknown>;/);
});

test('a webhook the check does not know fails', () => {
  const changed = (change) => (d) => { delivery(d); change(d.webhooks['thing.made'].post, d); };
  fails(changed((post) => { post.parameters.push({ name: 'X-FOG-Nonce', in: 'header' }); }),
    'parameters', /unknown parameter/);
  fails(changed((post) => { post.parameters.pop(); }), 'parameters', /no X-FOG-Signature/);
  fails(changed((post, d) => { d.components.schemas.EventThing.properties.type.const = 'other'; }),
    'EventThing/properties/type', /expected the const/);
  fails(changed((post, d) => { delete d.components.schemas.Event; }), 'schemas/UnknownFogEvent', /envelope/);
  fails((d) => { delivery(d); d.webhooks['thing.made'].get = {}; }, 'webhooks/thing.made', /unknown webhook key/);
});

test('a named type that may be null reads, another anyOf or const fails', () => {
  const document = probe();
  document.components.schemas.Kind = { type: 'string', enum: ['a'] };
  document.components.schemas.Widget.properties.kind = { anyOf: [ref('Kind'), { type: 'null' }] };
  assert.match(ts.emit(read(document, config)).get('types.ts'), /kind: Kind \| null;/);
  fails((d, p, s) => { s.Widget.properties.name = { anyOf: [{ type: 'string' }, { type: 'null' }] }; },
    'name/anyOf', /a \$ref or null/);
  fails((d, p, s) => { s.Widget.properties.name = { type: 'integer', const: 1 }; }, 'name/const', /string const/);
  fails((d, p, s) => { s.Widget.unevaluatedProperties = true; }, 'unevaluatedProperties', /only false/);
});

test('the server sends every field, so an answer type has no optional one', () => {
  const types = ts.emit(read(probe(), config)).get('types.ts');
  assert.match(types, /export interface Widget \{\n {2}id: number;\n {2}name: string;\n\}/);
});

test('each operation carries the summary and description of the document', () => {
  const document = probe();
  for (const [path, item] of Object.entries(document.paths)) {
    for (const [method, operation] of Object.entries(item)) {
      operation.summary = `About ${method} ${path}.`;
      operation.description = 'Ends */ safely.';
    }
  }
  const resources = ts.emit(read(document, config)).get('resources.ts');
  for (const [path, item] of Object.entries(document.paths)) {
    for (const method of Object.keys(item)) {
      // The comment end inside the text is split, so it cannot close early.
      const written = `About ${method} ${path}.`.replaceAll('*/', '* /');
      assert.ok(resources.includes(`${written} Ends * / safely. */\n`), `${method} ${path}`);
    }
  }
});

test('--check names the files that differ and writes nothing', async (t) => {
  const directory = await mkdtemp(join(tmpdir(), 'fog-gen-'));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const run = (check) => generate({ document: probe(), config, directory, emitter: ts, check });
  assert.deepEqual(await run(false), ['resources.ts', 'rules.ts', 'types.ts']);
  assert.deepEqual(await run(true), []);
  await writeFile(join(directory, 'types.ts'), 'edited');
  await writeFile(join(directory, 'old.ts'), `${ts.header}// stale\n`);
  assert.deepEqual(await run(true), ['old.ts', 'types.ts']);
  assert.equal(await readFile(join(directory, 'types.ts'), 'utf8'), 'edited');
  // Writing removes nothing: a file the generator does not write stays, and is named.
  assert.deepEqual(await run(false), ['old.ts', 'types.ts']);
  assert.deepEqual(await run(true), ['old.ts']);
});

test('a file the generator does not write is drift in each language, and writing names it too', async (t) => {
  const copy = await mkdtemp(join(tmpdir(), 'fog-gen-'));
  t.after(() => rm(copy, { recursive: true, force: true }));
  const root = fileURLToPath(new URL('../../../../', import.meta.url));
  for (const path of ['spec/generators', 'spec/openapi/fog-v2.json']) {
    await cp(join(root, path), join(copy, path), { recursive: true });
  }
  const run = (...args) => {
    const { status, stdout } = spawnSync(process.execPath, [join(copy, 'spec/generators/v2/generate.mjs'), ...args],
      { encoding: 'utf8' });
    return { status, stdout };
  };
  assert.equal(run().status, 0);
  for (const [lang, { outputDirectory }] of Object.entries(emitters)) {
    await mkdir(join(copy, outputDirectory, '__pycache__'));
    await writeFile(join(copy, outputDirectory, '__pycache__/a.pyc'), '');
    assert.deepEqual(run('--lang', lang, '--check'), { status: 0, stdout: '' });
    for (const extra of ['extra.txt', 'more/extra.txt']) {
      const file = join(outputDirectory, extra);
      await mkdir(dirname(join(copy, file)), { recursive: true });
      await writeFile(join(copy, file), 'by hand');
      for (const args of [['--check'], []]) {
        const { status, stdout } = run('--lang', lang, ...args);
        assert.equal(status, 1, `${lang} ${args}`);
        assert.ok(stdout.includes(file), stdout);
        assert.equal(await readFile(join(copy, file), 'utf8'), 'by hand');
      }
      await rm(join(copy, file));
    }
  }
});

test('git gives every generated file with LF on every system, as the check compares bytes', async () => {
  const document = JSON.parse(await readFile(new URL('../../../openapi/fog-v2.json', import.meta.url), 'utf8'));
  const root = fileURLToPath(new URL('../../../../', import.meta.url));
  for (const emitter of Object.values(emitters)) {
    for (const name of emitter.emit(read(document, config)).keys()) {
      const { stdout } = spawnSync('git', ['check-attr', 'eol', '--', join(emitter.outputDirectory, name)],
        { cwd: root, encoding: 'utf8' });
      assert.match(stdout, /: eol: lf\s*$/);
    }
  }
});

test('the committed output matches the pinned document, and two runs give the same bytes', async () => {
  const document = JSON.parse(await readFile(new URL('../../../openapi/fog-v2.json', import.meta.url), 'utf8'));
  const directory = fileURLToPath(new URL('../../../../typescript/src/generated/', import.meta.url));
  assert.deepEqual(await generate({ document, config, directory, emitter: ts, check: true }), []);
  assert.deepEqual([...ts.emit(read(document, config))], [...ts.emit(read(document, config))]);
});

test('anyOf, const, a $ref or an enum on an object component fails', () => {
  for (const [key, value] of [['anyOf', []], ['const', 'a'], ['$ref', '#/components/schemas/Page'], ['items', {}]]) {
    fails((d, p, s) => { s.Widget[key] = value; }, `Widget/${key}`, /not understood on an object/);
  }
});

test('a keyword beside a $ref that is not used fails, and an empty list of types', () => {
  fails((d, p, s) => { s.WidgetList.properties.page = { ...ref('Page'), pattern: 'a' }; },
    'page/pattern', /beside a \$ref/);
  fails((d, p, s) => { s.WidgetList.properties.page = { ...ref('Page'), type: 'object' }; },
    'page/type', /beside a \$ref/);
  fails((d, p, s) => { s.Widget.properties.name = { type: [] }; }, 'name/type', /empty list/);
  const document = probe();
  document.components.schemas.WidgetList.properties.page = { ...ref('Page'), description: 'd', maxLength: 1, default: 'x' };
  read(document, config);
});

test('an unknown key on a parameter, a response, a media type or a request body fails', () => {
  const list = (p) => p['/widgets'].get;
  fails((d, p) => { list(p).parameters = [{ name: 'q', in: 'query', content: {} }]; }, 'parameters/0/content',
    /unknown parameter keyword/);
  fails((d, p) => { p['/widgets/{id}'].get.parameters = [{ ...id, required: true }]; }, 'parameters/0/required',
    /unknown parameter keyword/);
  fails((d, p) => { list(p).responses[200].links = {}; }, 'responses/200/links', /unknown response keyword/);
  fails((d, p) => { list(p).responses[200].content['application/json'].example = 1; }, 'application/json/example',
    /unknown media keyword/);
  fails((d, p) => { p['/widgets'].post.requestBody.content['application/json'].encoding = {}; },
    'application/json/encoding', /unknown media keyword/);
  fails((d, p) => { p['/widgets'].post.requestBody.ref = 'x'; }, 'requestBody/ref', /unknown request body keyword/);
});

test('an optional request body fails, and a body on a GET or a DELETE', () => {
  fails((d, p) => { delete p['/widgets'].post.requestBody.required; }, '/widgets/post/requestBody', /optional/);
  fails((d, p) => { p['/widgets'].post.requestBody.required = false; }, '/widgets/post/requestBody', /optional/);
  fails((d, p) => { p['/widgets/{id}'].get.requestBody = body('WidgetPatch'); }, 'get/requestBody', /cannot have a body/);
  fails((d, p) => {
    p['/widgets/{id}'].delete = { operationId: 'Widget_Delete', parameters: [id], requestBody: body('WidgetPatch'),
      responses: { 204: {} } };
  }, 'delete/requestBody', /cannot have a body/);
});

test('the optional body of an action is an option of the call', () => {
  const spin = (required, more = {}) => (d, p, s) => {
    s.WidgetSpin = { ...object({ speed: { type: 'integer' } }), ...more };
    p['/widgets/{id}/actions/spin'].post.requestBody = { required, ...json('WidgetSpin') };
  };
  const files = (change) => {
    const model = broken(change)();
    return Object.fromEntries(Object.entries(emitters).map(([name, emitter]) => [name, emitter.emit(model)]));
  };
  const optional = files(spin(false));
  assert.match(optional.ts.get('resources.ts'),
    /spin\(id: number, options\?: CallOptions & PostOptions & \{ body\?: WidgetSpin \| undefined \}\)/);
  assert.match(optional.ts.get('resources.ts'), /id: true, body: 'option' \}/);
  assert.match(optional.py.get('resources.py'),
    /id: int,\n {8}\*,\n {8}body: t\.WidgetSpin \| None = None,[^]*?self\._transport\.send\([^]*?body=body,/);
  assert.match(optional.ps.get('Cmdlets.ps1'), /^ {8}\$Speed,$/m);
  const required = files(spin(true));
  assert.match(required.ts.get('resources.ts'), /spin\(id: number, body: WidgetSpin, options\?/);
  assert.match(required.py.get('resources.py'), /id: int,\n {8}body: t\.WidgetSpin,\n {8}\*,/);
  // PowerShell always sends the object, so no field can be required.
  fails(spin(false, { required: ['speed'] }), 'actions/spin/post/requestBody', /required field/);
  fails(spin(undefined), 'actions/spin/post/requestBody', /optional/);
});

test('the model keeps which writable fields are masked or write-only', () => {
  const document = probe();
  const { schemas } = document.components;
  schemas.Widget.properties.seen = { type: 'string', 'x-fog-sensitive': 'masked' };
  schemas.WidgetPatch.properties.seen = { type: 'string' };
  schemas.WidgetPatch.properties.key = { type: 'string', 'x-fog-sensitive': 'always' };
  schemas.WidgetPatch.properties.pass = { type: 'string', writeOnly: true };
  const model = read(document, config);
  assert.deepEqual(model.resources[0].masked, ['seen', 'key', 'pass']);
  assert.match(ts.emit(model).get('resources.ts'), /masked: \['seen', 'key', 'pass'\],/);
  assert.ok(model.schemas.every((s) => (s.properties ?? []).every((p) => !('masked' in p) && !('writeOnly' in p))));
});

test('exactly one of two optional properties gives a type that takes one', () => {
  const one = (extra) => (d, p, s) => {
    s.WidgetCreate = { ...object({ file: { type: 'string' }, 'files[]': { type: 'string' } }), minProperties: 1,
      maxProperties: 1, ...extra };
  };
  const document = probe();
  one({})(document, document.paths, document.components.schemas);
  assert.match(ts.emit(read(document, config)).get('types.ts'),
    /export type WidgetCreate =\n {2}\| \{ file: string; 'files\[\]'\?: never \}\n {2}\| \{ 'files\[\]': string; file\?: never \};/);
  fails(one({ maxProperties: 2 }), 'minProperties', /exactly one/);
  fails(one({ maxProperties: undefined }), 'minProperties', /exactly one/);
  fails(one({ required: ['file'] }), 'minProperties', /exactly one/);
});

test('the guard for known events lists every type the document names', () => {
  const document = probe();
  delivery(document);
  const events = ts.emit(read(document, config)).get('events.ts');
  assert.match(events, /new Set\(\[\n {2}'thing\.made',\n\]\)/);
  assert.match(events, /isKnownEvent = \(event: FogEvent\): event is KnownFogEvent/);
});

test('the resources file imports each module once', () => {
  const resources = ts.emit(read(probe(), config)).get('resources.ts');
  assert.equal(resources.match(/from '\.\.\/core\/resource\.js'/g).length, 1);
});

// A copy of the pinned document, changed.
const pinned = await readFile(new URL('../../../openapi/fog-v2.json', import.meta.url), 'utf8');
const stops = (change, what) => {
  const document = JSON.parse(pinned);
  change(document, document.components.schemas, document.components.parameters);
  assert.throws(() => read(document, config), (error) => error.name === 'ReadError' && what.test(error.message), `${what}`);
};
const without = (operation, name) => {
  operation.parameters = operation.parameters.filter((p) => !(p.$ref ?? '').endsWith(`/${name}`));
};
const named = (parameters, name) => Object.keys(parameters).find((key) => parameters[key].name === name);

test('a code the rules name that the document does not list stops the generator', () => {
  for (const code of ['route.not_found', 'idempotency.in_progress', 'rate_limit.auth_failures', 'auth.token_revoked']) {
    const change = (d, s) => { s.ProblemCode.enum = s.ProblemCode.enum.filter((c) => c !== code); };
    stops(change, new RegExp(code.replaceAll('.', '\\.')));
  }
});

test('a page without total, nextCursor or prevCursor, or with another type, stops the generator', () => {
  for (const [name, other] of [['total', { type: 'string' }], ['nextCursor', { type: 'integer' }],
    ['prevCursor', { type: 'string' }]]) {
    stops((d, s) => { delete s.Page.properties[name]; s.Page.required = s.Page.required.filter((r) => r !== name); },
      new RegExp(name));
    stops((d, s) => { s.Page.properties[name] = other; }, new RegExp(name));
  }
});

test('a parameter the clients do not handle, lack or cannot leave out stops the generator', () => {
  const op = (d, method, path) => d.paths[path][method];
  const query = { name: 'expand', in: 'query', schema: { type: 'string' } };
  const header = { name: 'X-Trace', in: 'header', schema: { type: 'string' } };
  for (const extra of [query, header]) {
    for (const [method, path] of [['get', '/hosts'], ['get', '/hosts/{id}'], ['patch', '/hosts/{id}'],
      ['post', '/hosts']]) {
      stops((d) => { (op(d, method, path).parameters ??= []).push(extra); }, /parameter/);
    }
  }
  stops((d) => { op(d, 'patch', '/hosts/{id}').parameters.push(
    op(d, 'get', '/hosts').parameters.find((p) => p.name === 'fields')); }, /do not handle/);
  for (const method of ['put', 'patch']) {
    stops((d) => without(op(d, method, '/hosts/{id}'), named(d.components.parameters, 'If-Match')), /If-Match/);
  }
  stops((d) => without(op(d, 'get', '/hosts'), named(d.components.parameters, 'cursor')), /cursor/);
  for (const name of ['If-Match', 'Idempotency-Key', 'cursor']) {
    stops((d, s, p) => { p[named(p, name)].required = true; }, /required/);
  }
  stops((d) => { op(d, 'get', '/hosts').parameters.find((p) => p.name === 'filter').required = true; }, /required/);
});

test('a POST that lists no Idempotency-Key is one the clients send none on', () => {
  const document = JSON.parse(pinned);
  assert.ok(!read(document, config).posts.keyless.includes('/hosts'));
  without(document.paths['/hosts'].post, named(document.components.parameters, 'Idempotency-Key'));
  assert.ok(read(document, config).posts.keyless.includes('/hosts'));
});

test('the mark format: password says which fields of an answer are secret', () => {
  const stored = (d, path) => d.paths[path].post.responses['201'];
  assert.deepEqual(read(JSON.parse(pinned), config).posts.secrets['/webhooks'], ['secret']);
  // Cache-Control with no marked field, and a marked field where none is hidden.
  stops((d) => { stored(d, '/hosts').headers['Cache-Control'] = {}; }, /format: password/);
  stops((d) => { d.paths['/hosts/{id}'].get.responses['200'].headers['Cache-Control'] = {}; }, /format: password/);
  stops((d, s) => { delete s.WebhookIssued.properties.secret.format; }, /format: password/);
  stops((d, s) => { s.Host.properties.name.format = 'password'; }, /format: password/);
});

test('a delete with no If-Match offers none', () => {
  const deletes = read(JSON.parse(pinned), config).resources.flatMap((r) => r.operations)
    .filter((op) => op.kind === 'delete' && !op.ifMatch).map((op) => op.path).sort();
  assert.deepEqual(deletes, ['/agent-tokens/{id}', '/boot-pins/{id}']);
});

test('a free-form object may say that it takes any member, and nothing else', () => {
  stops((d, s) => { s.AgentEnrollment.properties.identity.additionalProperties = false; }, /only true/);
});

test('a binary format in a union with another type stops the generator', () => {
  stops((d, s) => { s.Host.properties.name = { type: ['string', 'null'], format: 'binary' }; }, /binary/);
  stops((d, s) => { s.TextFilter.oneOf[0] = { type: 'string', format: 'binary' }; }, /binary/);
});
