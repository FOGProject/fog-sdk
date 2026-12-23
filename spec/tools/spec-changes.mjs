#!/usr/bin/env node
// MIT License
// Copyright (c) 2026 FOG Project
//
// Compares two OpenAPI documents of FOG, and writes what changed.
//
//   spec-changes.mjs same <old.json> <new.json>    exit 0 the same, 1 different
//   spec-changes.mjs record <folder> <commit> <date> <version>
//                                                  write its PROVENANCE.json
//   spec-changes.mjs title <new folder>            title of the pull request
//   spec-changes.mjs body <old root> <new root> [<file with problems>]
//                                                  its text. A root is this
//                                                  repository, or a copy
//
// A name in a document is data. It goes into the text as a code span only.

import { createHash } from 'node:crypto';
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

const METHODS = ['get', 'put', 'post', 'delete', 'patch', 'head', 'options'];
const CAP = 30;
const LONGEST_NAME = 150;

// The same text for the same content: the order of the keys has no meaning.
const text = (value) =>
  JSON.stringify(value, (key, v) =>
    v && typeof v === 'object' && !Array.isArray(v)
      ? Object.fromEntries(Object.entries(v).sort(([a], [b]) => (a < b ? -1 : 1)))
      : v,
  );

// The FOG version changes with each commit, and says nothing about the API. A
// document has it in `info`, and fog-api-spec.json in `source`.
function withoutVersion(document) {
  const copy = { ...document };
  if (copy.info) copy.info = { ...copy.info, 'x-fog-version': undefined };
  if (copy.source) copy.source = { ...copy.source, fogVersion: undefined };
  return copy;
}

export const same = (before, after) => text(withoutVersion(before)) === text(withoutVersion(after));

function operations(document) {
  const found = new Map();
  for (const [path, item] of Object.entries(document.paths ?? {})) {
    const shared = Object.fromEntries(Object.entries(item).filter(([key]) => !METHODS.includes(key)));
    for (const method of METHODS) {
      if (item[method]) found.set(`${method.toUpperCase()} ${path}`, { shared, operation: item[method] });
    }
  }
  return found;
}

// All that is not an operation or a schema.
function others(document) {
  const { paths, components = {}, ...rest } = withoutVersion(document);
  const found = new Map(Object.entries(rest));
  for (const [kind, entries] of Object.entries(components)) {
    if (kind === 'schemas') continue;
    for (const [name, entry] of Object.entries(entries)) found.set(`components/${kind}/${name}`, entry);
  }
  return found;
}

const schemas = (document) => new Map(Object.entries(document.components?.schemas ?? {}));

function difference(before, after) {
  const names = (map, test) => [...map.keys()].filter(test).sort();
  return {
    removed: names(before, (name) => !after.has(name)),
    added: names(after, (name) => !before.has(name)),
    changed: names(after, (name) => before.has(name) && text(before.get(name)) !== text(after.get(name))),
  };
}

export const changes = (before, after) => ({
  operations: difference(operations(before), operations(after)),
  schemas: difference(schemas(before), schemas(after)),
  others: difference(others(before), others(after)),
});

// A code span that the name cannot end: its fence is longer than each run of
// backticks in the name. A control character, a line end included, is a space.
export function code(name) {
  let shown = [...name.replace(/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]+/gu, ' ')];
  if (shown.length > LONGEST_NAME) shown = [...shown.slice(0, LONGEST_NAME), '…'];
  shown = shown.join('');
  const longest = Math.max(0, ...(shown.match(/`+/g) ?? []).map((run) => run.length));
  const fence = '`'.repeat(longest + 1);
  return longest ? `${fence} ${shown} ${fence}` : `${fence}${shown}${fence}`;
}

const items = (names) => [
  ...names.slice(0, CAP).map((name) => `- ${code(name)}`),
  ...(names.length > CAP ? [`- and ${names.length - CAP} more`] : []),
  '',
];
const list = (title, names) => (names.length ? [`**${title} (${names.length})**`, '', ...items(names)] : []);

export function lists(api, found) {
  const out = [
    ...list('Removed operations: can break users', found.operations.removed),
    ...list('Removed schemas: can break users', found.schemas.removed),
    ...list('Changed operations', found.operations.changed),
    ...list('Changed schemas', found.schemas.changed),
    ...list('Added operations', found.operations.added),
    ...list('Added schemas', found.schemas.added),
    ...list('Other parts that differ', Object.values(found.others).flat().sort()),
  ];
  return [`### API ${api}`, '', ...(out.length ? out : ['No difference.', ''])];
}

// The files with the public names of the v1 clients.
const SURFACES = { PowerShell: 'spec/generators/surface.txt', Python: 'python/surface.txt' };

// A command, class or export starts its line. Its parameters, methods and fields
// are the lines under it with an indent, and have its name in front.
function publicNames(file) {
  const found = new Map();
  let owner = '';
  for (const line of file.split('\n')) {
    const [, indent, name] = /^(\s*)((?:export )?[^\s(:*=#]+)/.exec(line) ?? [];
    if (!name) continue;
    if (!indent) owner = name;
    found.set(indent ? `${owner} ${name}` : name, indent ? owner : undefined);
  }
  return found;
}

// The names of `before` that `after` does not have. With a command, its
// parameters go too, and only the command counts.
function onlyIn(before, after) {
  return [...before].filter(([name, owner]) => !after.has(name) && (!owner || after.has(owner))).map(([name]) => name);
}

// surfaces: { client: [old file, new file] }
export function surface(surfaces) {
  const gone = [];
  const added = [];
  for (const [client, files] of Object.entries(surfaces)) {
    const [before, after] = files.map(publicNames);
    gone.push(...list(`${client} names that went away: can break users`, onlyIn(before, after)));
    added.push(`${onlyIn(after, before).length} for ${client}`);
  }
  return ['### Public names of the v1 clients', '', ...gone, `New names: ${added.join(', ')}.`, ''];
}

const decisions = (problems) =>
  problems.length
    ? [
        '### Decisions for `spec/fog-api-spec.json`',
        '',
        'The job could not build this file again, so its check is red. A person puts these decisions into',
        '`spec/overlay/fog-api-overlay.json`, runs `spec/tools/check-spec --write`, and commits both files:',
        '',
        ...items(problems),
      ]
    : [];

// The file comes from a job that ran code of another repository, and its values
// go into links and titles.
function checked(provenance) {
  const { repo, commit, fogVersion } = provenance;
  if (!/^https:\/\/github\.com\/[\w-]+\/[\w-]+$/.test(repo)) throw new Error('PROVENANCE.json: not a GitHub repository');
  if (!/^[0-9a-f]{40}$/.test(commit)) throw new Error('PROVENANCE.json: not a commit');
  if (!/^\d+(\.\d+)+(-[a-z]+\.\d+)?$/.test(fogVersion)) throw new Error('PROVENANCE.json: not a FOG version');
  for (const { api, file } of provenance.documents) {
    if (!/^v\d+$/.test(api) || file !== `fog-${api}.json`) throw new Error('PROVENANCE.json: not a document');
  }
  return provenance;
}

const json = (path) => JSON.parse(readFileSync(path, 'utf8'));

export const title = (provenance) => `Pin the FOG API documents of ${checked(provenance).fogVersion}`;

export function body(before, after, readBefore, readAfter, surfaces, problems = []) {
  checked(before);
  checked(after);
  if (before.repo !== after.repo) throw new Error('PROVENANCE.json: another repository');
  const commit = ({ repo, commit: id, fogVersion }) => `[\`${id.slice(0, 7)}\`](${repo}/commit/${id}) (${fogVersion})`;
  const found = after.documents.map(({ api, file }) => [api, changes(readBefore(file), readAfter(file))]);
  return [
    'The FOG API documents changed. The nightly job `spec update` made this pull request and keeps it up to date.',
    'It never merges. After a commit of a person on this branch, the job leaves the branch alone.',
    '',
    `- Old pin: ${commit(before)}`,
    `- New pin: ${commit(after)}`,
    `- [Compare the two commits](${before.repo}/compare/${before.commit}...${after.commit})`,
    '',
    ...decisions(problems),
    ...surface(surfaces),
    ...found.flatMap(([api, difference]) => lists(api, difference)),
  ].join('\n');
}

function record(folder, commit, date, version) {
  const file = join(folder, 'PROVENANCE.json');
  const provenance = json(file);
  Object.assign(provenance, { commit, date, fogVersion: version });
  for (const entry of provenance.documents) {
    const bytes = readFileSync(join(folder, entry.file));
    const document = JSON.parse(bytes);
    entry.sha256 = createHash('sha256').update(bytes).digest('hex');
    entry.paths = Object.keys(document.paths).length;
    entry.operations = operations(document).size;
    entry.schemas = Object.keys(document.components.schemas).length;
  }
  writeFileSync(file, `${JSON.stringify(checked(provenance), null, 4)}\n`);
}

function main([command, ...args]) {
  const provenance = (folder) => json(join(folder, 'PROVENANCE.json'));
  const reader = (folder) => (file) => json(join(folder, file));
  if (command === 'same' && args.length === 2) process.exitCode = same(json(args[0]), json(args[1])) ? 0 : 1;
  else if (command === 'record' && args.length === 4) record(...args);
  else if (command === 'title' && args.length === 1) console.log(title(provenance(args[0])));
  else if (command === 'body' && args.length >= 2) {
    const [oldRoot, newRoot, file] = args;
    const [before, after] = [oldRoot, newRoot].map((root) => join(root, 'spec/openapi'));
    const surfaces = {};
    for (const [client, path] of Object.entries(SURFACES)) {
      surfaces[client] = [oldRoot, newRoot].map((root) => readFileSync(join(root, path), 'utf8'));
    }
    const problems = file && existsSync(file) ? readFileSync(file, 'utf8').split('\n').filter(Boolean) : [];
    console.log(body(provenance(before), provenance(after), reader(before), reader(after), surfaces, problems));
  } else throw new Error('usage: spec-changes.mjs same|record|title|body ...');
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    main(process.argv.slice(2));
  } catch (error) {
    console.error(error.message);
    process.exitCode = 2;
  }
}
