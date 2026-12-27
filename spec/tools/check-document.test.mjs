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

const changed = (change) => {
  const document = structuredClone(pinned);
  change(document);
  return document;
};
const strange = changed((document) => {
  const get = { ...structuredClone(document.paths[PART].get), operationId: 'HardwareModel_GetDeeper' };
  document.paths[`${PART}/deeper/still`] = { get };
});

test('the pinned document adds nothing and has no problem', () => {
  assert.deepEqual(check(pinned, pinned, config), { added: [], problems: [] });
});

test('a new operation that the generator knows is listed', () => {
  const old = changed((document) => delete document.paths[PART].get);
  assert.deepEqual(check(pinned, old, config), { added: [{ path: PART, method: 'get' }], problems: [] });
});

test('a shape that the generator refuses is one problem, not one for each language', () => {
  const { problems } = check(strange, pinned, config);
  assert.equal(problems.length, 1);
  assert.match(problems[0].what, /deeper\/still\/get: unknown operation shape/);
  assert.equal(problems[0].old, false);
});

test('a gap of the old document is marked as old', () => {
  const { problems } = check(strange, strange, config);
  assert.deepEqual(problems.map((problem) => problem.old), [true]);
});

test('an unknown keyword on a field is a problem', () => {
  const document = changed(({ components }) => {
    const [field] = Object.values(components.schemas.HardwareModel.properties);
    field.contentEncoding = 'base64';
  });
  assert.match(check(document, pinned, config).problems[0].what, /contentEncoding: unknown schema keyword/);
});

test('an operation that a language drops is a problem', () => {
  const old = changed((document) => delete document.paths[PART].get);
  const deaf = {
    emit: (model) => emitters.ts.emit({
      ...model,
      resources: model.resources.map((resource) => ({
        ...resource, operations: resource.operations.filter((op) => !(op.path === PART && op.method === 'GET')),
      })),
      schemas: [],
    }),
  };
  const { problems } = check(pinned, old, config, { deaf });
  assert.deepEqual(problems.map((problem) => problem.what), [`GET ${PART} is not in the deaf client`]);
});
