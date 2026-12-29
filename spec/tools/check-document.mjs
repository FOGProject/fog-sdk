#!/usr/bin/env node
// MIT License
// Copyright (c) 2026 FOG Project
//
// node spec/tools/check-document.mjs <new v2 document> <old v2 document>
//
// Does the v2 generator know what the new document adds? fogproject runs it on
// a pull request (.github/workflows/sdk-generator.yml there), so a gap shows
// before the merge and not in the nightly spec update. It writes no file.
//
// Exit 1: the generator refuses something that the old document does not have,
//         a new operation or field does not reach a client, or a new error
//         code has no class.
// Exit 2: the check itself failed.
// A gap that the old document has too is a warning.

import { readFileSync, realpathSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
import { emitters } from '../generators/v2/generate.mjs';
import { METHODS, read, ReadError } from '../generators/v2/reader.mjs';

// The clients that have a type for each field. PowerShell answers with what the
// server sent, and takes the fields to send from the model.
const TYPED = ['ts', 'py'];

const operations = (document) =>
  Object.entries(document.paths ?? {}).flatMap(([path, item]) =>
    METHODS.filter((method) => item[method]).map((method) => `${method.toUpperCase()} ${path}`));
const fields = (document) =>
  Object.entries(document.components?.schemas ?? {}).flatMap(([schema, { properties }]) =>
    Object.keys(properties ?? {}).map((field) => `${schema}.${field}`));
const codes = (document) => document.components?.schemas?.ProblemCode?.enum ?? [];
const hasFamily = (code, families) => families.some(({ match }) =>
  match.startsWith('*') ? code.endsWith(match.slice(1))
    : match.endsWith('*') ? code.startsWith(match.slice(0, -1)) : code === match);
const added = (list, document, old) => {
  const before = new Set(list(old));
  return list(document).filter((name) => !before.has(name));
};

// Takes the part that the reader refused out of the document, so that the reader
// can go on to the next one. False when that part cannot go.
const takeOut = (document, where) => {
  for (const [path, item] of Object.entries(document.paths ?? {})) {
    if (where === `#/paths/${path}`) return delete document.paths[path];
    for (const method of Object.keys(item)) {
      const at = `#/paths/${path}/${method}`;
      if (where !== at && !where.startsWith(`${at}/`)) continue;
      delete item[method];
      return true;
    }
  }
  for (const [name, schema] of Object.entries(document.components?.schemas ?? {})) {
    const at = `#/components/schemas/${name}`;
    if (where !== at && !where.startsWith(`${at}/`)) continue;
    for (const field of Object.keys(schema.properties ?? {})) {
      if (where !== `${at}/properties/${field}` && !where.startsWith(`${at}/properties/${field}/`)) continue;
      delete schema.properties[field];
      if (schema.required) schema.required = schema.required.filter((one) => one !== field);
      return true;
    }
    // What refers to it still finds a schema.
    const plain = JSON.stringify({ type: 'object' });
    if (JSON.stringify(schema) === plain) return false;
    document.components.schemas[name] = JSON.parse(plain);
    return true;
  }
  return false;
};

// All that the generator refuses, and the model of the rest. The reader and each
// emitter stop at the first refusal, so one gap would hide the next.
const readAll = (source, config, languages) => {
  const document = structuredClone(source);
  const refused = [];
  for (;;) {
    try {
      const model = read(document, config);
      for (const emitter of Object.values(languages)) emitter.emit(structuredClone(model));
      return { refused, model };
    } catch (error) {
      if (!(error instanceof ReadError)) throw error;
      refused.push(error.message);
      if (!takeOut(document, error.where)) return { refused, model: null };
    }
  }
};

export function check(document, old, config, languages = emitters) {
  const { refused, model } = readAll(document, config, languages);
  const before = new Set(refused.length ? readAll(old, config, languages).refused : []);
  const result = {
    added: [...added(operations, document, old), ...added(fields, document, old),
      ...added(codes, document, old).map((code) => `error code ${code}`)],
    problems: refused.filter((what) => !before.has(what)),
    old: refused.filter((what) => before.has(what)),
    leftOut: [],
  };
  // The tests of the clients stop at a code with no class, after the merge.
  const known = new Set(codes(old));
  for (const code of codes(document).filter((one) => !hasFamily(one, config.errorFamilies ?? []))) {
    result[known.has(code) ? 'old' : 'problems'].push(`the error code ${code} has no class in errorFamilies`);
  }
  if (!model) {
    const last = refused.at(-1);
    if (before.has(last)) {
      result.problems.push(...result.added.map((what) => `${what} cannot be checked before this gap is closed: ${last}`));
    }
    return result;
  }

  // Without the item, the code of a client that has it is different.
  const emit = (emitter) => JSON.stringify([...emitter.emit(structuredClone(model))]);
  const full = Object.fromEntries(Object.entries(languages).map(([name, emitter]) => [name, emit(emitter)]));
  const reaches = (what, list, index, names) => {
    const [item] = list.splice(index, 1);
    for (const name of names) {
      if (emit(languages[name]) === full[name]) result.problems.push(`${what} is not in the ${name} client`);
    }
    list.splice(index, 0, item);
  };
  const isRefused = (where) => refused.some((what) => what.startsWith(`${where}:`) || what.startsWith(`${where}/`));

  for (const what of added(operations, document, old)) {
    const [method, path] = what.split(' ');
    if (isRefused(`#/paths/${path}/${method.toLowerCase()}`) || refused.some((one) => one.startsWith(`#/paths/${path}:`))) continue;
    const list = model.resources.map((resource) => resource.operations)
      .find((all) => all.some((op) => op.method === method && op.path === path));
    if (!list) result.problems.push(`${what} is not in the model`);
    else reaches(what, list, list.findIndex((op) => op.method === method && op.path === path), Object.keys(languages));
  }
  for (const what of added(fields, document, old)) {
    const [, name, field] = /^([^.]+)\.(.*)$/s.exec(what);
    const at = `#/components/schemas/${name}`;
    // The schema itself went away, or this field did.
    if (refused.some((one) => one.startsWith(at) && /^(:|\/(?!properties\/))/.test(one.slice(at.length))) ||
      isRefused(`${at}/properties/${field}`)) continue;
    const list = model.schemas.find((schema) => schema.name === (config.naming.schemas[name] ?? name))?.properties ?? [];
    const index = list.findIndex((property) => property.name === field);
    if (index < 0) result.leftOut.push(what);
    else reaches(what, list, index, Object.keys(languages).filter((language) => TYPED.includes(language)));
  }
  return result;
}

// A name of the document is data: a line break would start a new command.
const escapeData = (text) => text.replace(/%/g, '%25').replace(/\r/g, '%0D').replace(/\n/g, '%0A');

function main([newFile, oldFile]) {
  if (!newFile || !oldFile) throw new Error('usage: check-document.mjs <new v2 document> <old v2 document>');
  const json = (file) => JSON.parse(readFileSync(file, 'utf8'));
  const config = json(new URL('../generators/v2.config.json', import.meta.url));
  const result = check(json(newFile), json(oldFile), config);
  const print = (start, list, end = '') => list.forEach((what) => console.log(`${start}${escapeData(what)}${end}`));
  print('new: ', result.added);
  print('::notice title=Not in the clients::', result.leftOut,
    ' is read-only in a request, or only for another FOG server. If a client must have it, change fog-sdk.');
  print('::warning title=fog-sdk is behind::The base branch has this gap already: ', result.old);
  print('::error title=fog-sdk does not know this yet::', result.problems,
    '. Teach spec/generators/v2 in FOGProject/fog-sdk.');
  if (result.problems.length) process.exitCode = 1;
  else console.log(`${result.added.length} new items. The v2 generator knows each one that has no message above.`);
}

// The real path: started through a link, it would do nothing and pass.
if (process.argv[1] && import.meta.url === pathToFileURL(realpathSync(process.argv[1])).href) {
  try {
    main(process.argv.slice(2));
  } catch (error) {
    console.log(`::error title=The check failed::${escapeData(error.message)}`);
    process.exitCode = 2;
  }
}
