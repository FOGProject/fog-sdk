// MIT License
// Copyright (c) 2026 FOG Project
//
// The example of the README compiles under the strictest options, and runs.

import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';
import { json, page, stub } from './stub.mjs';

const run = promisify(execFile);
const root = fileURLToPath(new URL('..', import.meta.url));

test('the README example compiles with exactOptionalPropertyTypes, and runs', { timeout: 60_000 }, async (t) => {
  const host = json(200, { id: 5, name: 'lab01', description: 'd' }, { etag: '"1"' });
  const server = await stub(t, (seen) => {
    if (seen.method === 'GET' && seen.url.startsWith('/fog/api/v2/hosts?')) return page([{ id: 5, name: 'lab01' }]);
    return host;
  });
  // A Windows checkout can end its lines with CRLF.
  const readme = readFileSync(new URL('../README.md', import.meta.url), 'utf8').replaceAll('\r\n', '\n');
  const source = /^```ts\n(.*?)^```/ms.exec(readme)[1]
    .replace("baseUrl: 'https://fog.example.com/fog',", `baseUrl: '${server.url}', allowHttp: true,`);
  // Inside the package, so the import by its name resolves.
  const folder = mkdtempSync(`${root}/.readme-`);
  t.after(() => rmSync(folder, { recursive: true, force: true }));
  writeFileSync(`${folder}/example.mts`, source);
  await run(process.execPath, [`${root}/node_modules/typescript/bin/tsc`, '--strict', '--exactOptionalPropertyTypes',
    '--target', 'es2022', '--module', 'nodenext', '--types', 'node', `${folder}/example.mts`], { cwd: root })
    .catch((error) => assert.fail(error.stdout));
  await run(process.execPath, [`${folder}/example.mjs`],
    { env: { ...process.env, FOG_TOKEN: 'fog_readme', FOG_SDK_SILENCE_PREVIEW: '1' } });
  assert.ok(server.requests.length >= 6, `only ${server.requests.length} requests`);
});
