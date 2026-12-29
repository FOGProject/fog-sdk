// MIT License
// Copyright (c) 2026 FOG Project

import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import { emitters } from '../generators/v2/generate.mjs';
import { check } from './check-document.mjs';

const json = (path) => JSON.parse(readFileSync(new URL(path, import.meta.url), 'utf8'));
const pinned = json('../openapi/fog-v2.json');
const config = json('../generators/v2.config.json');
const PART = '/hardware-models/{id}/firmware-minimums';
const FIELD = { type: ['string', 'null'] };

const changed = (change, from = pinned) => {
  const document = structuredClone(from);
  change(document);
  return document;
};
const deeper = (name) => (document) => {
  const get = { ...structuredClone(document.paths[PART].get), operationId: `HardwareModel_Get${name}` };
  document.paths[`${PART}/${name.toLowerCase()}`] = { get };
};
const refusal = (name) => `#/paths/${PART}/${name.toLowerCase()}/get: unknown operation shape`;
const without = (path, method) => changed((document) => delete document.paths[path][method]);
// A client that lost one operation or field, and nothing else.
const deaf = (emitter, lose) => ({ emit: (model) => { lose(model); return emitter.emit(model); } });

test('the pinned document adds nothing and has no problem', () => {
  assert.deepEqual(check(pinned, pinned, config), { added: [], problems: [], old: [], leftOut: [] });
});

test('a new operation that the generator knows is listed', () => {
  const { added, problems } = check(pinned, without(PART, 'get'), config);
  assert.deepEqual([added, problems], [[`GET ${PART}`], []]);
});

test('each shape that the generator refuses is a problem', () => {
  const document = changed(deeper('Two'), changed(deeper('One')));
  assert.deepEqual(check(document, pinned, config).problems, [refusal('One'), refusal('Two')]);
});

test('a gap of the old document is old, and does not hide a new one', () => {
  const old = changed(deeper('One'));
  const document = changed((copy) => {
    deeper('Two')(copy);
    copy.components.schemas.Host.properties.brandNew = { ...FIELD, contentEncoding: 'base64' };
  }, old);
  const result = check(document, old, config);
  assert.deepEqual(result.old, [refusal('One')]);
  assert.deepEqual(result.problems.sort(), [
    '#/components/schemas/Host/properties/brandNew/contentEncoding: unknown schema keyword', refusal('Two'),
  ].sort());
});

test('a gap that shows when another one goes away is still old', () => {
  const both = changed(deeper('Two'), changed(deeper('One')));
  const result = check(changed(deeper('Two')), both, config);
  assert.deepEqual([result.problems, result.old], [[], [refusal('Two')]]);
});

// The first two also change a type or a list of paths when the document loses them.
for (const [method, path] of [['put', '/ouis/{id}'], ['post', '/images/{id}/actions/change-engine'], ['get', PART]]) {
  for (const language of Object.keys(emitters)) {
    test(`${method} ${path} that the ${language} client drops is a problem`, () => {
      const what = `${method.toUpperCase()} ${path}`;
      const lossy = deaf(emitters[language], (model) => model.resources.forEach((resource) => {
        resource.operations = resource.operations.filter((op) => `${op.method} ${op.path}` !== what);
      }));
      const { problems } = check(pinned, without(path, method), config, { [language]: lossy });
      assert.deepEqual(problems, [`${what} is not in the ${language} client`]);
    });
  }
}

test('a new field reaches the clients, and a client that drops it is a problem', () => {
  const document = changed(({ components }) => { components.schemas.Host.properties.brandNew = FIELD; });
  assert.deepEqual(check(document, pinned, config).problems, []);
  const lossy = deaf(emitters.py, (model) => {
    const host = model.schemas.find((schema) => schema.name === 'Host');
    host.properties = host.properties.filter((property) => property.name !== 'brandNew');
  });
  assert.deepEqual(check(document, pinned, config, { py: lossy }).problems, ['Host.brandNew is not in the py client']);
});

test('a field that a request leaves out is named', () => {
  const document = changed(({ components: { schemas } }) => {
    schemas.Host.properties.brandNew = { ...FIELD, readOnly: true };
    schemas.HostPatch.properties.brandNew = FIELD;
  });
  const { problems, leftOut } = check(document, pinned, config);
  assert.deepEqual([problems, leftOut], [[], ['HostPatch.brandNew']]);
});

test('a gap that only an emitter refuses is old when the base has it, and hides nothing', () => {
  const old = changed(({ components }) => { components.schemas.HostPatch.properties.name.description = 'a \u2013 b'; });
  const same = check(old, old, config);
  assert.deepEqual(same.problems, []);
  assert.notDeepEqual(same.old, []);
  assert.deepEqual(check(changed(deeper('Two'), old), old, config).problems, [refusal('Two')]);
  assert.notDeepEqual(check(old, pinned, config).problems, []);
});

test('an old gap that cannot go makes each new item a problem', () => {
  const old = changed((document) => { document.strange = {}; });
  assert.deepEqual(check(old, old, config).problems, []);
  const [problem, ...more] = check(changed(deeper('Two'), old), old, config).problems;
  assert.match(problem, /\/two cannot be checked before this gap is closed: #\/strange: unknown top-level key/);
  assert.deepEqual(more, []);
});

test('an old gap in one schema or field does not hide a lost field', () => {
  const old = changed(({ components: { schemas } }) => {
    schemas.HostPatch.properties.name.contentEncoding = 'base64';
    schemas.Host.properties.name.contentEncoding = 'base64';
  });
  const document = changed(({ components }) => { components.schemas.Host.properties.brandNew = FIELD; }, old);
  const lossy = deaf(emitters.py, (model) => {
    const host = model.schemas.find((schema) => schema.name === 'Host');
    host.properties = host.properties.filter((property) => property.name !== 'brandNew');
  });
  assert.deepEqual(check(document, old, config, { py: lossy }).problems, ['Host.brandNew is not in the py client']);
});

test('a new error code without a class is a problem, and an old one is old', () => {
  const coded = changed(({ components }) => components.schemas.ProblemCode.enum.push('brand.new', 'auth.brand_new'));
  const { added, problems } = check(coded, pinned, config);
  assert.deepEqual(added, ['error code brand.new', 'error code auth.brand_new']);
  assert.deepEqual(problems, ['the error code brand.new has no class in errorFamilies']);
  assert.deepEqual(check(coded, coded, config).old, problems);
});
