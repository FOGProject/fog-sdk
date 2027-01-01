// MIT License
// Copyright (c) 2026 FOG Project
//
// Reads the v2 OpenAPI document into a language-neutral model. Every emitter
// reads that model and nothing else. Anything the reader does not understand
// fails with its location: nothing is skipped.

export class ReadError extends Error {
  constructor(where, what) {
    super(`${where}: ${what}`);
    this.name = 'ReadError';
    this.where = where;
  }
}

const fail = (where, what) => {
  throw new ReadError(where, what);
};

export const METHODS = ['get', 'post', 'put', 'patch', 'delete'];
const OPERATION_KEYS = new Set([
  'operationId', 'summary', 'description', 'tags', 'parameters', 'requestBody', 'responses', 'x-fog-permission',
  'x-fog-token-scope', 'security',
]);
const SCHEMA_KEYS = new Set([
  'type', 'properties', 'required', 'additionalProperties', 'items', 'enum', '$ref', 'readOnly', 'writeOnly',
  'format', 'default', 'description', 'minimum', 'maximum', 'maxLength', 'minLength', 'pattern', 'minItems',
  'maxItems', 'x-fog-sql-default', 'x-fog-sensitive', 'example', 'anyOf', 'const', 'unevaluatedProperties',
  'minProperties', 'maxProperties',
]);
// Siblings of a $ref that are known to change no type. Any other would be
// dropped unseen.
const REF_SIBLINGS = new Set(['$ref', 'description', 'default', 'maxLength', 'readOnly', 'writeOnly', 'x-fog-sensitive']);
const INLINE_PARAMETER_KEYS = new Set([
  'name', 'in', 'required', 'description', 'schema', 'style', 'explode', 'example',
]);
const RESPONSE_KEYS = new Set(['description', 'headers', 'content']);
const MEDIA_KEYS = new Set(['schema']);
const BODY_KEYS = new Set(['required', 'description', 'content']);
// The headers of a delivery that the hand-written webhook check knows.
const EVENT_HEADERS = ['X-FOG-Event', 'X-FOG-Delivery', 'X-FOG-Timestamp', 'X-FOG-Signature'];
const SCALARS = ['string', 'integer', 'number', 'boolean', 'null'];
const PARAMETERS = {
  'path id': 'id',
  'path profileId': 'profileId',
  'path revisionId': 'revisionId',
  'query limit': 'limit',
  'query cursor': 'cursor',
  'header Idempotency-Key': 'idempotencyKey',
  'header If-Match': 'ifMatch',
  'header If-None-Match': 'ifNoneMatch',
  'header FOG-Task-Confirmation': 'taskConfirmation',
};
// What the clients handle on each kind of operation, and what they always send
// there. Nothing else may be on it, and none of these may be required. A POST
// that does not list Idempotency-Key refuses one: it goes in `posts.keyless`.
const HANDLED = {
  list: ['query cursor', 'query limit', 'query fields', 'query sort', 'query filter'],
  get: ['query fields', 'header If-None-Match'],
  create: ['header Idempotency-Key'],
  action: ['header Idempotency-Key', 'header FOG-Task-Confirmation'],
  put: ['header If-Match'],
  replace: ['header If-Match'],
  patch: ['header If-Match'],
  delete: ['header If-Match'],
  read: [],
};
const SENT = {
  list: 'query cursor',
  replace: 'header If-Match',
  patch: 'header If-Match',
};
// The action of a list under /remote-export, one path for each kind of record.
const EXPORT = 'PeerExport';
// The methods of a resource that no operation of the document names: the clients
// add them, so an operation of that name would be lost.
const ADDED = ['modify'];
const CRUD = { list: 'List', create: 'Create', get: 'Get', replace: 'Replace', patch: 'Patch', delete: 'Delete' };
const ROOT_KEYS = new Set([
  'openapi', 'info', 'servers', 'security', 'x-fog-paging', 'tags', 'paths', 'webhooks', 'components',
]);
const PARAMETER_KEYS = new Set(['name', 'in', 'required', 'description', 'schema']);
const PARAMETER_SCHEMA_KEYS = new Set(['type', 'format', 'maxLength', 'minimum', 'maximum', 'default']);
// The size of an integer. The clients read each integer the same way, so it
// changes no code.
const INTEGER_FORMATS = new Set(['int32', 'int64']);
// A line break or another control character would break the generated text.
const CONTROL = /[\u0000-\u001f\u007f\u2028\u2029]/;

const integerFormat = (schema, where) => {
  if (schema.format === undefined) return;
  if (schema.type !== 'integer' || !INTEGER_FORMATS.has(schema.format)) fail(`${where}/format`, 'unknown integer format');
};

const onlyKeys = (object, allowed, where, what) => {
  for (const key of Object.keys(object)) if (!allowed.has(key)) fail(`${where}/${key}`, what);
};

// The words of a name, so each language can case them.
export const words = (name) =>
  name
    .replace(/([a-z0-9])([A-Z])/g, '$1 $2')
    .replace(/([A-Z]+)([A-Z][a-z])/g, '$1 $2')
    .split(/[^A-Za-z0-9]+/)
    .filter(Boolean)
    .map((word) => word.toLowerCase());

export const pascal = (name) => words(name).map((word) => word[0].toUpperCase() + word.slice(1)).join('');

// Two names that differ only in case or separators clash in some language.
const caseKey = (name) => words(name).join('');

const unique = (seen, name, where) => {
  const key = caseKey(name);
  if (seen.has(key)) fail(where, `name "${name}" clashes with "${seen.get(key)}" after casing`);
  seen.set(key, name);
};

const refName = (ref, kind, where) => {
  const prefix = `#/components/${kind}/`;
  if (typeof ref !== 'string' || !ref.startsWith(prefix)) fail(where, `expected a $ref to ${prefix}, got ${ref}`);
  return ref.slice(prefix.length);
};

// Leaves out what only another FOG server asks for: a query parameter of a
// remote export, and the other answer that it gives. The clients never send it,
// so they always get the plain page. The config names each one, so a new one
// still fails. A path has one entry for each parameter. When the document has it, all that the config names
// with it must be there as well.
const withoutServerOnly = (document, serverOnly) => {
  const plain = structuredClone(document);
  const all = plain.components?.schemas ?? {};
  const entries = Object.entries(serverOnly ?? {}).flatMap(([path, asks]) => asks.map((ask) => [path, ask]));
  for (const [path, { parameter, answer, properties = [], schemas = [] }] of entries) {
    const where = `#/paths/${path}/get`;
    const operation = plain.paths?.[path]?.get;
    const asked = operation?.parameters?.find((entry) => entry.name === parameter);
    if (!asked) continue;
    if (asked.required) fail(`${where}/parameters`, `the parameter ${parameter} is required`);
    operation.parameters = operation.parameters.filter((entry) => entry !== asked);
    if (answer) {
      const plainPage = `#/components/schemas/${answer}`;
      const schema = operation.responses?.['200']?.content?.['application/json']?.schema;
      const choice = all[String(schema?.$ref).split('/').pop()];
      const either = choice?.anyOf ?? choice?.oneOf ?? [];
      if (!either.some((one) => one.$ref === plainPage)) fail(`${where}/responses/200`, `${answer} is not one of the answers`);
      schema.$ref = plainPage;
    }
    for (const [name, property] of properties.map((one) => one.split('.'))) {
      if (!all[name]?.properties?.[property]) fail(`#/components/schemas/${name}`, `no property ${property}`);
      if (all[name].required?.includes(property)) fail(`#/components/schemas/${name}`, `${property} is always sent`);
      delete all[name].properties[property];
    }
    for (const name of schemas) {
      if (!all[name]) fail(`#/components/schemas/${name}`, 'the config names it, and the document has no such schema');
      delete all[name];
    }
  }
  return plain;
};

export function read(source, config) {
  const document = withoutServerOnly(source, config.serverOnly);
  if (!String(document.openapi).startsWith('3.1')) fail('#/openapi', `expected 3.1, got ${document.openapi}`);
  onlyKeys(document, ROOT_KEYS, '#', 'unknown top-level key');
  const components = document.components ?? {};
  const rawSchemas = components.schemas ?? {};

  // The clients take the base URL from the caller and send a Bearer token.
  // Anything else at the top would be silently wrong.
  const [server, ...others] = Array.isArray(document.servers) ? document.servers : [];
  if (others.length || !server?.url?.endsWith('/api/v2') || Object.keys(server).join() !== 'url') {
    fail('#/servers', 'expected one server, a url that ends in /api/v2');
  }
  const bearer = (scheme) =>
    (scheme?.type === 'http' && scheme.scheme === 'bearer') ||
    (scheme?.type === 'oauth2' && Object.keys(scheme.flows ?? {}).join() === 'clientCredentials');
  // `scoped` is whether a client credentials scheme may name scopes. The clients
  // send their one token either way, and the server checks the scopes.
  const checkSecurity = (list, where, scoped) => {
    if (!Array.isArray(list) || !list.length) fail(where, 'expected a list');
    list.forEach((requirement, index) => {
      const [[name, scopes] = [], ...more] = Object.entries(requirement ?? {});
      const scheme = components.securitySchemes?.[name];
      const known = (scoped && scheme?.flows?.clientCredentials?.scopes) || {};
      if (more.length || !Array.isArray(scopes) || !bearer(scheme) ||
        scopes.some((scope) => !Object.hasOwn(known, scope))) {
        fail(`${where}/${index}`, 'expected one Bearer or client credentials scheme, and no unknown scope');
      }
    });
  };
  checkSecurity(document.security, '#/security', false);

  const schemaName = (name) => config.naming.schemas[name] ?? name;

  const bodyRef = (schema, where) => {
    if (!schema?.$ref) fail(where, 'inline body: a request or response body must be a $ref to a named schema');
    const name = refName(schema.$ref, 'schemas', where);
    if (!rawSchemas[name]) fail(where, `unknown schema ${name}`);
    return name;
  };

  // A type inside a schema: a scalar, a reference, a list or a union of those.
  const typeOf = (schema, where) => {
    for (const key of Object.keys(schema)) {
      if (!SCHEMA_KEYS.has(key)) fail(`${where}/${key}`, 'unknown schema keyword');
    }
    // The one anyOf form understood: a named type that may also be null.
    if (schema.anyOf) {
      const [named, nothing, ...rest] = schema.anyOf;
      if (rest.length || !named?.$ref || nothing?.type !== 'null' || Object.keys(nothing).length !== 1 ||
        schema.type !== undefined) {
        fail(`${where}/anyOf`, 'only a $ref or null is understood');
      }
      return { kind: 'union', of: [typeOf(named, `${where}/anyOf/0`), { kind: 'null' }] };
    }
    if (schema.const !== undefined) {
      if (schema.type !== 'string' || typeof schema.const !== 'string' || CONTROL.test(schema.const)) {
        fail(`${where}/const`, 'only a string const is understood');
      }
      return { kind: 'const', value: schema.const };
    }
    if (schema.$ref) {
      onlyKeys(schema, REF_SIBLINGS, where, 'a keyword beside a $ref that is not used');
      const name = refName(schema.$ref, 'schemas', where);
      if (!rawSchemas[name]) fail(where, `unknown schema ${name}`);
      return { kind: 'ref', name: schemaName(name) };
    }
    if (schema.enum) fail(where, 'inline enum: an enum must be a named schema');
    if (schema.properties) fail(where, 'inline object: an object must be a named schema');
    if (Array.isArray(schema.type)) {
      if (schema.format === 'binary') fail(`${where}/format`, 'a binary format in a union with another type');
      if (!schema.type.length) fail(`${where}/type`, 'an empty list of types');
      // A list that can be null: what it holds belongs to the list.
      return {
        kind: 'union',
        of: schema.type.map((type) => typeOf(type === 'array' ? { type, items: schema.items } : { type }, where)),
      };
    }
    if (schema.type === 'array') {
      if (!schema.items) fail(where, 'array without items');
      return { kind: 'array', items: typeOf(schema.items, `${where}/items`) };
    }
    // An object with nothing said about its members, such as an event's data.
    if (schema.type === 'object') {
      onlyKeys(schema, new Set(['type', 'description', 'readOnly', 'additionalProperties']), where,
        'an inline object may only be free-form');
      if (schema.additionalProperties !== undefined && schema.additionalProperties !== true) {
        fail(`${where}/additionalProperties`, 'only true is understood on a free-form object');
      }
      return { kind: 'map' };
    }
    if (schema.type === 'string' && schema.format === 'binary') return { kind: 'binary' };
    if (SCALARS.includes(schema.type)) return { kind: schema.type };
    return fail(where, `unknown schema type ${JSON.stringify(schema.type)}`);
  };

  const schemas = new Map();
  const schemaNames = new Map();
  // One type for a request and an answer is right only when each field is
  // always there, and can be sent.
  const bothWays = new Set();
  for (const [name, schema] of Object.entries(rawSchemas)) {
    const where = `#/components/schemas/${name}`;
    const renamed = schemaName(name);
    unique(schemaNames, renamed, where);
    const base = { name: renamed, description: schema.description };
    if (schema.enum) {
      onlyKeys(schema, new Set(['type', 'format', 'enum', 'description']), where, 'unknown enum keyword');
      integerFormat(schema, where);
      const fits = { string: (value) => typeof value === 'string', integer: Number.isSafeInteger }[schema.type];
      if (!fits || !schema.enum.every(fits)) fail(where, 'only a string or an integer enum is understood');
      if (schema.enum.some((value) => CONTROL.test(value))) fail(`${where}/enum`, 'control character in a value');
      // Every enum is open: a newer server can answer a value that is not here.
      schemas.set(renamed, { ...base, kind: 'enum', type: schema.type, values: schema.enum });
    } else if (schema.oneOf) {
      // One filter value: the plain value, or a named object of operators.
      const [value, operators, ...rest] = schema.oneOf;
      const extra = Object.keys(schema).filter((key) => key !== 'oneOf' && key !== 'description');
      if (extra.length) fail(`${where}/${extra[0]}`, 'unknown schema keyword');
      const target = operators?.$ref ? rawSchemas[refName(operators.$ref, 'schemas', `${where}/oneOf/1`)] : null;
      if (rest.length || !SCALARS.includes(value?.type) || target?.type !== 'object') {
        fail(`${where}/oneOf`, 'only a plain value or a $ref to an operator object is understood');
      }
      const of = [typeOf(value, `${where}/oneOf/0`), typeOf(operators, `${where}/oneOf/1`)];
      if (of[0].kind === 'binary') fail(`${where}/oneOf/0`, 'a binary format in a union with another type');
      schemas.set(renamed, { ...base, kind: 'union', of });
    } else if (schema.type === 'object') {
      for (const key of Object.keys(schema)) {
        if (!SCHEMA_KEYS.has(key)) fail(`${where}/${key}`, 'unknown schema keyword');
      }
      for (const key of ['anyOf', 'const', '$ref', 'enum', 'items']) {
        if (schema[key] !== undefined) fail(`${where}/${key}`, 'not understood on an object');
      }
      // The one use understood: exactly one of the properties is sent.
      const one = schema.minProperties !== undefined || schema.maxProperties !== undefined;
      if (one && (schema.minProperties !== 1 || schema.maxProperties !== 1 || schema.required?.length)) {
        fail(`${where}/minProperties`, 'only exactly one of optional properties is understood');
      }
      if (schema.additionalProperties !== undefined && schema.additionalProperties !== false) {
        fail(`${where}/additionalProperties`, 'only false is understood');
      }
      if (schema.unevaluatedProperties !== undefined && schema.unevaluatedProperties !== false) {
        fail(`${where}/unevaluatedProperties`, 'only false is understood');
      }
      if (Object.keys(schema.properties ?? {}).some((property) => CONTROL.test(property))) {
        fail(`${where}/properties`, 'control character in a name');
      }
      const required = new Set(schema.required ?? []);
      for (const property of required) {
        if (!schema.properties?.[property]) fail(`${where}/required`, `${property} is not a property`);
      }
      const properties = Object.entries(schema.properties ?? {}).map(([property, value]) => ({
        name: property,
        type: typeOf(value, `${where}/properties/${property}`),
        required: required.has(property),
        readOnly: value.readOnly === true,
        // Masked, or never answered: what was sent cannot be read back.
        masked: value['x-fog-sensitive'] !== undefined || value.writeOnly === true,
        description: value.description,
      }));
      // An object with no properties is free-form.
      const kind = schema.properties ? 'object' : 'map';
      schemas.set(renamed, { ...base, kind, properties, ...(one ? { exactlyOne: true } : {}) });
      if (properties.length && properties.every((p) => p.required && !p.readOnly && !p.masked)) bothWays.add(renamed);
    } else {
      fail(where, `unknown component schema of type ${JSON.stringify(schema.type)}`);
    }
  }

  // A code the rules act on must be one the server can answer: a renamed code
  // would turn a rule off unseen.
  const codeEnum = schemas.get(schemaName('Problem'))?.properties?.find((property) => property.name === 'code')?.type;
  const listed = schemas.get(codeEnum?.name)?.values ?? [];
  const { delete: gone, retry, auth } = config.rules;
  for (const name of [...gone.notGoneCodes, ...retry.retryCodes.map((rule) => rule.code), ...retry.neverRetryCodes,
    ...auth.refreshCodes]) {
    if (!listed.includes(name)) fail('#/components/schemas/Problem/properties/code', `the code enum lacks ${name}`);
  }

  // A shared parameter is what the clients are written for, so it may not
  // change shape unseen.
  for (const [name, target] of Object.entries(components.parameters ?? {})) {
    const where = `#/components/parameters/${name}`;
    onlyKeys(target, PARAMETER_KEYS, where, 'unknown parameter keyword');
    const known = PARAMETERS[`${target.in} ${target.name}`];
    if (!known) fail(where, `unknown parameter ${target.in} ${target.name}`);
    const type = target.in === 'path' || known === 'limit' ? 'integer' : 'string';
    if (target.schema?.type !== type) fail(`${where}/schema`, `expected ${type}`);
    onlyKeys(target.schema, PARAMETER_SCHEMA_KEYS, `${where}/schema`, 'unknown parameter schema keyword');
    integerFormat(target.schema, `${where}/schema`);
  }

  const parameter = (entry, where) => {
    if (entry.$ref) {
      const name = refName(entry.$ref, 'parameters', where);
      const target = components.parameters?.[name];
      if (!target) fail(where, `unknown parameter ${name}`);
      onlyKeys(entry, new Set(['$ref']), where, 'unknown parameter keyword');
      // Every shared parameter was checked above.
      return { kind: PARAMETERS[`${target.in} ${target.name}`], path: target.in === 'path' };
    }
    onlyKeys(entry, INLINE_PARAMETER_KEYS, where, 'unknown parameter keyword');
    if (entry.in === 'query' && (entry.name === 'fields' || entry.name === 'sort')) {
      if (entry.style !== 'form' || entry.explode !== false) fail(where, `${entry.name} must be one comma list`);
      const item = bodyRef(entry.schema?.items, `${where}/schema/items`);
      return { kind: entry.name, schema: schemaName(item) };
    }
    if (entry.in === 'query' && entry.name === 'filter') {
      if (entry.style !== 'deepObject') fail(where, 'filter must be a deepObject');
      const fields = Object.entries(entry.schema?.properties ?? {}).map(([field, value]) => {
        const at = `${where}/schema/properties/${field}`;
        if (!value.$ref) fail(at, 'a filter field must be a $ref to a filter value schema');
        const type = typeOf(value, at);
        if (schemas.get(type.name)?.kind !== 'union') fail(at, `${type.name} is not a filter value schema`);
        return { name: field, type };
      });
      return { kind: 'filter', fields };
    }
    return fail(where, `unknown parameter ${entry.in} ${entry.name}`);
  };

  // The success schema of an operation, or null for no content. Every error
  // answer must be the one Problem schema. `secret` is whether the server says
  // the success answer must not be stored.
  const passwords = (name) => Object.entries(document.components.schemas[name]?.properties ?? {})
    .filter(([, property]) => property.format === 'password').map(([field]) => field);
  const responses = (operation, where, isAction) => {
    let success;
    const bodies = new Set();
    let secret = false;
    for (const [status, response] of Object.entries(operation.responses ?? {})) {
      const at = `${where}/responses/${status}`;
      if (response.$ref) fail(at, 'a referenced response is not understood');
      onlyKeys(response, RESPONSE_KEYS, at, 'unknown response keyword');
      const content = Object.entries(response.content ?? {});
      for (const [type, media] of content) onlyKeys(media, MEDIA_KEYS, `${at}/content/${type}`, 'unknown media keyword');
      if (/^[45]/.test(status)) {
        const [type, media] = content[0] ?? [];
        if (content.length !== 1 || type !== 'application/problem+json' || bodyRef(media.schema, at) !== 'Problem') {
          fail(at, 'an error answer must be application/problem+json with the Problem schema');
        }
      } else if (/^2/.test(status)) {
        let name = null;
        if (content.length) {
          const [type, media] = content[0];
          if (content.length !== 1 || type !== 'application/json') fail(at, `unknown content type ${type}`);
          name = schemaName(bodyRef(media.schema, `${at}/content/${type}/schema`));
        }
        if (success !== undefined && (success === null) !== (name === null)) {
          fail(at, 'a success answer with a body beside one with no body');
        }
        success = name;
        bodies.add(name);
        secret ||= response.headers?.['Cache-Control'] !== undefined;
      } else if (status !== '304') {
        fail(at, 'unknown status');
      }
    }
    if (success === undefined) fail(where, 'no success answer');
    // Two answers, such as done and started, are one named type: either of them.
    if (bodies.size > 1) {
      if (!isAction) fail(where, 'two success answers with different bodies');
      if (secret || [...bodies].some((name) => passwords(name).length)) {
        fail(where, 'two success answers with different bodies, and a secret');
      }
      success = `${operation.operationId.replace('_', '')}Answer`;
      unique(schemaNames, success, `${where}/responses`);
      schemas.set(success, { name: success, kind: 'union', of: [...bodies].map((name) => ({ kind: 'ref', name })) });
    }
    return { responseSchema: success, secret };
  };

  // A secret field is one that the document marks `format: password`. The clients
  // hide it only in the answer of a POST that says Cache-Control, so a mark on
  // any other answer stops here, not in somebody's console.
  const secretFields = (name, secret, method, where) => {
    const fields = passwords(name);
    if (!secret && !fields.length) return fields;
    if (method !== 'post' || !secret || !fields.length) {
      fail(where, `only a post with Cache-Control and a format: password field is understood as a secret (${name})`);
    }
    return fields;
  };

  // The content of a request body, which must be required. Only an action can
  // have an optional one.
  const bodyContent = (body, where, optional = false) => {
    onlyKeys(body ?? {}, BODY_KEYS, where, 'unknown request body keyword');
    if (body?.required !== true && !(optional && body.required === false)) {
      fail(where, 'an optional request body is not understood');
    }
    const content = Object.entries(body.content ?? {});
    for (const [type, media] of content) onlyKeys(media, MEDIA_KEYS, `${where}/content/${type}`, 'unknown media keyword');
    return content;
  };

  const request = (method, operation, where, isAction) => {
    if (!operation.requestBody) return { requestSchema: null, multipart: false, optionalBody: false };
    if (method === 'get' || method === 'delete') fail(`${where}/requestBody`, `a ${method} cannot have a body`);
    const content = bodyContent(operation.requestBody, `${where}/requestBody`, isAction);
    const [type, media] = content[0] ?? [];
    if (content.length !== 1 || (type !== 'application/json' && type !== 'multipart/form-data')) {
      fail(`${where}/requestBody`, `unknown content type ${type}`);
    }
    const multipart = type === 'multipart/form-data';
    const requestSchema = schemaName(bodyRef(media.schema, `${where}/requestBody/content/${type}/schema`));
    const optionalBody = operation.requestBody.required === false;
    // PowerShell sends an object with no fields when the caller gives none.
    if (optionalBody && (multipart || schemas.get(requestSchema).properties?.some((property) => property.required))) {
      fail(`${where}/requestBody`, 'an optional request body with a required field or a form is not understood');
    }
    return { requestSchema, multipart, optionalBody };
  };

  const parameterRules = (kind, entries, where) => {
    const seen = entries.map((entry) =>
      (entry.$ref ? components.parameters[refName(entry.$ref, 'parameters', where)] : entry))
      .filter((entry) => entry.in !== 'path');
    for (const entry of seen) {
      const name = `${entry.in} ${entry.name}`;
      if (!HANDLED[kind].includes(name)) fail(`${where}/parameters`, `the clients do not handle the parameter ${name}`);
      if (entry.required) fail(`${where}/parameters`, `the parameter ${name} is required`);
    }
    if (SENT[kind] && !seen.some((entry) => `${entry.in} ${entry.name}` === SENT[kind])) {
      fail(`${where}/parameters`, `no parameter ${SENT[kind]}, which the clients send`);
    }
  };

  const shape = (method, path, where) => {
    const parts = path.split('/').slice(1);
    const segment = parts[0];
    const literal = (part) => /^[a-z][a-z0-9-]*$/.test(part ?? '');
    if (!literal(segment)) fail(where, 'unknown path shape');
    if (parts.length === 1) {
      if (method === 'get') return { segment, kind: 'collection', subPath: '', hasId: false };
      if (method === 'post') return { segment, kind: 'create', subPath: '', hasId: false };
    } else if (parts.length === 2 && segment === 'remote-export' && literal(parts[1]) && method === 'get') {
      // Each has its own kind of record, so each is a resource of its own.
      return { segment: parts.join('/'), kind: 'export', subPath: '', hasId: false };
    } else if (parts[1] === '{id}') {
      const kinds = { get: 'get', put: 'replace', patch: 'patch', delete: 'delete' };
      if (parts.length === 2 && kinds[method]) return { segment, kind: kinds[method], subPath: '/{id}', hasId: true };
      const action =
        (parts.length === 3 && literal(parts[2])) ||
        (parts.length === 4 && parts[2] === 'actions' && literal(parts[3]));
      if (method === 'post' && action) {
        return { segment, kind: 'action', subPath: `/${parts.slice(1).join('/')}`, hasId: true };
      }
      const childId = (part) => /^\{(?:profileId|revisionId)\}$/.test(part ?? '');
      const nested = parts.length >= 4
        && parts.slice(2).every((part, index) => index % 2 === 0 ? literal(part) : childId(part));
      if (nested && (method === 'get' || method === 'post' || method === 'patch' || method === 'delete')) {
        return { segment, kind: method === 'get' ? 'part' : 'action', subPath: `/${parts.slice(1).join('/')}`, hasId: true };
      }
      // What belongs to one object, read as a whole.
      if (method === 'get' && parts.length === 3 && literal(parts[2])) {
        return { segment, kind: 'part', subPath: `/${parts.slice(1).join('/')}`, hasId: true };
      }
      // What belongs to one object, replaced as a whole.
      if (method === 'put' && parts.length === 3 && literal(parts[2])) {
        return { segment, kind: 'put', subPath: `/${parts.slice(1).join('/')}`, hasId: true };
      }
    }
    return fail(where, 'unknown operation shape');
  };

  const resources = new Map();
  const groups = new Map();
  const operationIds = new Set();
  // The POSTs the hand-written cores treat another way, by their path.
  const posts = { keyless: [], secrets: {} };
  for (const [path, item] of Object.entries(document.paths ?? {})) {
    for (const key of Object.keys(item)) {
      if (!METHODS.includes(key)) fail(`#/paths/${path}/${key}`, 'unknown path item key');
    }
    for (const method of METHODS.filter((name) => item[name])) {
      const operation = item[method];
      const where = `#/paths/${path}/${method}`;
      for (const key of Object.keys(operation)) {
        if (!OPERATION_KEYS.has(key)) fail(`${where}/${key}`, 'unknown operation key');
      }
      if (operation.security !== undefined) checkSecurity(operation.security, `${where}/security`, true);
      const id = operation.operationId;
      if (!id) fail(where, 'missing operationId');
      if (operationIds.has(id)) fail(where, `operationId ${id} is not unique`);
      operationIds.add(id);
      const [group, action, ...extra] = id.split('_');
      if (!group || !action || extra.length) fail(`${where}/operationId`, `${id} is not Group_Action`);

      const { segment, kind: shaped, subPath, hasId } = shape(method, path, where);
      const parameters = (operation.parameters ?? []).map((entry, index) =>
        parameter(entry, `${where}/parameters/${index}`));
      // A list has the id parameter only when its path has one.
      const has = (kind) => parameters.some((entry) => entry.kind === kind);
      const pathNames = [...path.matchAll(/\{([A-Za-z]+)\}/g)].map((hit) => hit[1]);
      const declared = parameters.filter((entry) => entry.path).map((entry) => entry.kind);
      if (pathNames.length !== declared.length || new Set(declared).size !== declared.length
          || pathNames.some((name) => !declared.includes(name))) {
        fail(where, 'the id parameters do not match the path');
      }
      const pathParameters = pathNames.filter((name) => name !== 'id');
      const { responseSchema, secret } = responses(operation, where, shaped === 'action');
      const { requestSchema, multipart, optionalBody } = request(method, operation, where, shaped === 'action');

      let kind = shaped;
      if (shaped === 'collection' || shaped === 'export' || shaped === 'part') {
        const answer = schemas.get(responseSchema);
        const paged = [config.paging.items, config.paging.page].every((name) =>
          answer?.properties?.some((property) => property.name === name));
        if (shaped === 'export' && !paged) fail(where, 'unknown operation shape');
        kind = paged ? 'list' : 'read';
      }
      // A part of one object that is read in pages is a resource of its own, whose list takes the id.
      const owned = shaped === 'part' && kind === 'list';
      parameterRules(kind, operation.parameters ?? [], where);
      if (method === 'post' && !has('idempotencyKey')) posts.keyless.push(path);
      const hidden = secretFields(responseSchema, secret, method, where);
      if (hidden.length) posts.secrets[path] = hidden;
      const expected = shaped === 'export' ? EXPORT : owned ? `List${pascal(path.split('/').pop())}` : CRUD[kind];
      if (expected && action !== expected) fail(`${where}/operationId`, `expected ${group}_${expected}`);
      if (['create', 'replace', 'patch', 'put'].includes(kind) && !requestSchema) fail(where, 'a write without a body');
      if (['get', 'create', 'replace', 'patch', 'read'].includes(kind) && !responseSchema) fail(where, 'no response body');

      let itemSchema = responseSchema;
      if (kind === 'list') {
        const rows = schemas.get(responseSchema).properties.find((p) => p.name === config.paging.items).type;
        if (rows.kind !== 'array' || rows.items.kind !== 'ref') fail(where, 'list rows must be a named schema');
        itemSchema = rows.items.name;
        const page = schemas.get(responseSchema).properties.find((p) => p.name === config.paging.page).type;
        const assumed = {
          [config.paging.total]: ['integer'],
          [config.paging.nextCursor]: ['null', 'string'],
          [config.paging.prevCursor]: ['null', 'string'],
        };
        for (const [name, kinds] of Object.entries(assumed)) {
          const found = schemas.get(page.name)?.properties.find((p) => p.name === name)?.type;
          if (!found) fail(where, `the page has no ${name}`);
          const actual = (found.of ?? [found]).map((t) => t.kind).sort();
          if (actual.join() !== kinds.join()) fail(where, `the page's ${name} is not ${kinds.join(' or ')}`);
        }
      }

      // A free-form body would become a type with no fields, so nothing could
      // be sent in it.
      if (requestSchema && schemas.get(requestSchema).kind !== 'object') {
        fail(`#/components/schemas/${requestSchema}`, 'a request body needs named properties');
      }

      const home = owned ? path.slice(1) : segment;
      if (!resources.has(home)) {
        resources.set(home, { path: `/${home}`, noun: null, operations: [] });
      }
      const resource = resources.get(home);
      // A list of one object has the group of that object.
      if (!groups.has(segment)) groups.set(segment, group);
      if (groups.get(segment) !== group) {
        fail(`${where}/operationId`, `group ${group} differs from ${groups.get(segment)}`);
      }
      // The emitters write it as an action. Only its rules are its own.
      if (kind === 'put') kind = 'action';
      const query = {};
      for (const entry of parameters) {
        if (entry.kind === 'fields' || entry.kind === 'sort') query[entry.kind] = entry.schema;
        if (entry.kind === 'filter') query.filter = entry.fields;
      }
      resource.operations.push({
        kind,
        name: config.naming.operations[id] ?? (kind === 'action' || kind === 'read' ? action : kind),
        method: method.toUpperCase(),
        path,
        subPath: owned ? '' : subPath,
        hasId,
        ...(pathParameters.length ? { pathParameters } : {}),
        ifMatch: has('ifMatch'),
        taskConfirmation: has('taskConfirmation'),
        itemSchema,
        requestSchema,
        responseSchema,
        multipart,
        optionalBody,
        summary: operation.summary,
        description: operation.description,
        query,
      });
    }
  }

  const accessors = new Map();
  for (const [segment, resource] of resources) {
    resource.accessor = segment.replace('/{id}', '');
    unique(accessors, resource.accessor, `#/paths${resource.path}`);
    const names = new Map();
    for (const operation of resource.operations) {
      const where = `#/paths/${operation.path}/${operation.method.toLowerCase()}`;
      if (ADDED.includes(caseKey(operation.name))) fail(where, `the clients add a method ${operation.name} themselves`);
      unique(names, operation.name, where);
    }
    const typed = resource.operations.find((op) => op.kind === 'list' || op.kind === 'get');
    resource.noun = typed?.itemSchema ?? groups.get(segment);

    // A field is read-only when the resource's own schema says so. The request
    // schemas do not repeat it, so their copy of the field is dropped here.
    const own = schemas.get(typed?.itemSchema)?.properties ?? [];
    const readOnly = new Set(own.filter((p) => p.readOnly).map((p) => p.name));
    const masked = new Set(own.filter((p) => p.masked).map((p) => p.name));
    for (const operation of resource.operations) {
      if (!['create', 'replace', 'patch'].includes(operation.kind)) continue;
      const where = `#/components/schemas/${operation.requestSchema}`;
      if (operation.requestSchema === typed?.itemSchema) fail(where, 'one schema is both the object and a request body');
      const body = schemas.get(operation.requestSchema);
      for (const property of body.properties) {
        if (property.required && readOnly.has(property.name)) {
          fail(`${where}/required`, `${property.name} is read-only and required`);
        }
      }
      body.properties = body.properties.filter((p) => !readOnly.has(p.name) && !p.readOnly);
      if (operation.kind === 'patch') {
        resource.writable = body.properties.map((p) => p.name);
        resource.masked = body.properties.filter((p) => p.masked || masked.has(p.name)).map((p) => p.name);
      }
    }
  }

  // The deliveries FOG sends, one for each event type.
  const events = [];
  for (const [type, item] of Object.entries(document.webhooks ?? {})) {
    const where = `#/webhooks/${type}`;
    onlyKeys(item, new Set(['post']), where, 'unknown webhook key');
    const operation = item.post;
    if (!operation) fail(where, 'a webhook is a post');
    onlyKeys(operation, OPERATION_KEYS, `${where}/post`, 'unknown operation key');
    const id = operation.operationId;
    if (!id) fail(`${where}/post`, 'missing operationId');
    if (operationIds.has(id)) fail(`${where}/post`, `operationId ${id} is not unique`);
    operationIds.add(id);
    const headers = (operation.parameters ?? []).map((entry) => {
      if (entry.in !== 'header' || !EVENT_HEADERS.includes(entry.name)) {
        fail(`${where}/post/parameters`, `unknown parameter ${entry.in} ${entry.name}`);
      }
      return entry.name;
    });
    for (const name of EVENT_HEADERS) {
      if (!headers.includes(name)) fail(`${where}/post/parameters`, `no ${name} header`);
    }
    const [[media, content] = [], ...more] = bodyContent(operation.requestBody, `${where}/post/requestBody`);
    if (media !== 'application/json' || more.length) fail(`${where}/post/requestBody`, 'expected application/json');
    const name = schemaName(bodyRef(content.schema, `${where}/post/requestBody`));
    const declared = schemas.get(name).properties?.find((property) => property.name === 'type')?.type;
    if (declared?.kind !== 'const' || declared.value !== type) {
      fail(`#/components/schemas/${name}/properties/type`, `expected the const ${type}`);
    }
    events.push({ type, schema: name });
  }
  // The body of any delivery, a type this package does not know included.
  const envelope = schemaName(config.events.envelope);
  if (events.length && schemas.get(envelope)?.kind !== 'object') {
    fail(`#/components/schemas/${envelope}`, 'the envelope of the webhooks is missing');
  }

  // What an answer can hold, and what a request can. The server sends every
  // field of an object it answers with; a request holds what the caller chose.
  const reach = (names) => {
    const seen = new Set();
    const visitType = (type) => {
      if (type.kind === 'ref') visit(type.name);
      if (type.kind === 'array') visitType(type.items);
      if (type.kind === 'union') type.of.forEach(visitType);
    };
    const visit = (name) => {
      if (!name || seen.has(name)) return;
      seen.add(name);
      const schema = schemas.get(name);
      (schema.properties ?? []).forEach((property) => visitType(property.type));
      (schema.of ?? []).forEach(visitType);
    };
    names.forEach(visit);
    return seen;
  };
  const operations = [...resources.values()].flatMap((resource) => resource.operations);
  const answered = reach(operations.map((op) => op.responseSchema));
  const sent = reach(operations.map((op) => op.requestSchema));
  const asked = reach(operations.flatMap(({ query }) =>
    [query.fields, query.sort, ...(query.filter ?? []).map((field) => field.type.name)]));
  for (const schema of schemas.values()) {
    if (schema.kind === 'object') {
      if (answered.has(schema.name) && sent.has(schema.name) && !bothWays.has(schema.name)) {
        fail(`#/components/schemas/${schema.name}`, 'one object schema is in a request and in an answer');
      }
      schema.answer = answered.has(schema.name);
    }
    // The emitters read an enum of the query as text.
    if (schema.kind === 'enum' && schema.type !== 'string' && asked.has(schema.name)) {
      fail(`#/components/schemas/${schema.name}`, 'an integer enum in a query is not understood');
    }
    for (const property of schema.properties ?? []) {
      delete property.readOnly;
      delete property.masked;
    }
  }

  return {
    preview: document.info?.['x-fog-stability'] === 'preview',
    paging: config.paging,
    rules: config.rules,
    errorFamilies: config.errorFamilies,
    errorStatuses: config.errorStatuses,
    posts,
    resources: [...resources.values()],
    events: { envelope: events.length ? envelope : null, known: events },
    schemas: [...schemas.values()],
  };
}
