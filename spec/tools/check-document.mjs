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
// Exit 1 when the generator refuses the new document, or drops a new operation.
// Exit 0 with a warning when it refuses the old document for the same reason:
// then the pull request did not add the gap.

import { readFileSync, realpathSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
import { emitters } from '../generators/v2/generate.mjs';
import { read } from '../generators/v2/reader.mjs';

const METHODS = ['get', 'post', 'put', 'patch', 'delete'];

export const operations = (document) =>
  Object.entries(document.paths ?? {}).flatMap(([path, item]) =>
    METHODS.filter((method) => item[method]).map((method) => ({ path, method })));

// All the generated text of one language, or the reason that there is none.
const emit = (document, config, emitter) => {
  try {
    return { text: JSON.stringify([...emitter.emit(read(structuredClone(document), config))]) };
  } catch (error) {
    return { refused: error.message };
  }
};

const without = (document, { path, method }) => {
  const rest = structuredClone(document);
  delete rest.paths[path][method];
  if (!METHODS.some((name) => rest.paths[path][name])) delete rest.paths[path];
  return rest;
};

export function check(document, old, config, languages = emitters) {
  const problems = [];
  const texts = {};
  for (const [language, emitter] of Object.entries(languages)) {
    const { text, refused } = emit(document, config, emitter);
    if (refused === undefined) texts[language] = text;
    else problems.push({ what: refused, old: emit(old, config, emitter).refused === refused });
  }
  const before = new Set(operations(old).map(({ path, method }) => `${method} ${path}`));
  const added = operations(document).filter(({ path, method }) => !before.has(`${method} ${path}`));
  // An operation that the clients have changes their code when it goes away.
  for (const operation of added) {
    const rest = without(document, operation);
    for (const [language, text] of Object.entries(texts)) {
      if (emit(rest, config, languages[language]).text === text) {
        problems.push({ what: `${operation.method.toUpperCase()} ${operation.path} is not in the ${language} client`, old: false });
      }
    }
  }
  const unique = [...new Map(problems.map((problem) => [problem.what, problem])).values()];
  return { added, problems: unique };
}

function main([newFile, oldFile]) {
  if (!newFile || !oldFile) throw new Error('usage: check-document.mjs <new v2 document> <old v2 document>');
  const json = (file) => JSON.parse(readFileSync(file, 'utf8'));
  const config = json(new URL('../generators/v2.config.json', import.meta.url));
  const { added, problems } = check(json(newFile), json(oldFile), config);
  // A name of the document is data: a line break would start a new command.
  const line = (text) => text.replace(/%/g, '%25').replace(/\r/g, '%0D').replace(/\n/g, '%0A');
  for (const { path, method } of added) console.log(`new: ${line(`${method.toUpperCase()} ${path}`)}`);
  for (const { what, old } of problems) {
    console.log(old
      ? `::warning title=fog-sdk is behind::${line(`The base branch has this gap already: ${what}`)}`
      : `::error title=fog-sdk does not know this yet::${line(`${what}. Teach spec/generators/v2 in FOGProject/fog-sdk.`)}`);
  }
  if (problems.some((problem) => !problem.old)) process.exitCode = 1;
  else if (!problems.length) console.log('The v2 generator knows all of the document.');
}

// The real path: started through a link, it would do nothing and pass.
if (process.argv[1] && import.meta.url === pathToFileURL(realpathSync(process.argv[1])).href) main(process.argv.slice(2));
