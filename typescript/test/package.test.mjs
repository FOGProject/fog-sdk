// MIT License
// Copyright (c) 2026 FOG Project

import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { cpSync, existsSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { preview } from '../dist/generated/rules.js';
import { VERSION } from '../dist/index.js';

const root = new URL('..', import.meta.url);
const read = (path) => readFileSync(new URL(path, root), 'utf8');
const manifest = JSON.parse(read('package.json'));

test('PK-1 the version is the SDK\'s own, and is stable when the API is', () => {
  assert.equal(VERSION, manifest.version);
  assert.match(manifest.version, preview ? /^\d+\.\d+\.\d+-preview\.\d+$/ : /^\d+\.\d+\.\d+$/);
  assert.equal(manifest.publishConfig.tag, preview ? 'preview' : undefined);
});

test('PK-2 the package text says preview while the API is one', () => {
  for (const text of [manifest.description, read('README.md')]) assert.equal(/preview/i.test(text), preview);
});

test('PK-2 the first import warns once while the API is a preview, and can be silenced', () => {
  const script = "await import('./dist/index.js'); await import('./dist/index.js');";
  const stderr = (silence) => {
    const env = { ...process.env, ...(silence ? { FOG_SDK_SILENCE_PREVIEW: '1' } : {}) };
    if (!silence) delete env.FOG_SDK_SILENCE_PREVIEW;
    return spawnSync(process.execPath, ['--input-type=module', '-e', script],
      { cwd: fileURLToPath(root), env, encoding: 'utf8' }).stderr;
  };
  assert.equal((stderr(false).match(/FogPreviewWarning/g) ?? []).length, preview ? 1 : 0);
  assert.equal(stderr(true), '');
});

test('PK-3 the package ships its types', () => {
  assert.equal(manifest.types, './dist/index.d.ts');
  assert.deepEqual(manifest.files, ['dist', 'CHANGELOG.md']);
  for (const file of ['dist/index.d.ts', 'dist/generated/types.d.ts', 'dist/generated/resources.d.ts']) {
    assert.ok(existsSync(new URL(file, root)), file);
  }
});

test('the package has no runtime dependency', () => {
  assert.equal(manifest.dependencies, undefined);
  assert.equal(manifest.peerDependenciesMeta.undici.optional, true);
});

// Changing this list changes the public API.
const PUBLIC = [
  'ClientCredentials', 'FogApiError', 'FogAuthenticationError', 'FogClient', 'FogConflictError',
  'FogConnectionError', 'FogError', 'FogIdempotencyError', 'FogNotFoundError', 'FogPermissionError',
  'FogPluginError', 'FogPreconditionFailedError', 'FogRateLimitError', 'FogRequestError', 'FogServerError',
  'FogTimeoutError', 'FogValidationError', 'FogWebhookSignatureError', 'StaticToken', 'VERSION', 'isKnownEvent', 'verifyWebhook',
];

test('the package exports exactly this list, and no internal or test hook', async () => {
  assert.deepEqual(Object.keys(await import('../dist/index.js')).sort(), [...PUBLIC].sort());
  assert.doesNotMatch(read('dist/index.d.ts'), /export \*(?! from '\.\/generated)/);
  assert.doesNotMatch(read('dist/index.d.ts'), /Clock|systemClock/);
  assert.doesNotMatch(read('dist/core/transport.d.ts'), /\bclock\b|\brandom\b/);
  assert.doesNotMatch(read('dist/core/webhooks.d.ts'), /compare/);
  assert.doesNotMatch(read('dist/core/credentials.d.ts'), /\bnow\b|postOnce/);
});

test('PK-3 a strict consumer with no @types/node compiles', (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'fog-sdk-consumer-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const installed = join(dir, 'node_modules/@fogproject/sdk');
  cpSync(fileURLToPath(new URL('dist', root)), join(installed, 'dist'), { recursive: true });
  cpSync(fileURLToPath(new URL('package.json', root)), join(installed, 'package.json'));
  writeFileSync(join(dir, 'package.json'), '{"type":"module"}');
  writeFileSync(join(dir, 'use.ts'), [
    "import { FogClient, StaticToken, verifyWebhook } from '@fogproject/sdk';",
    "export const fog = new FogClient({ baseUrl: 'https://a.example/fog', credential: new StaticToken('t') });",
    "export const event = verifyWebhook('{}', {}, 's');",
  ].join('\n'));
  writeFileSync(join(dir, 'tsconfig.json'), JSON.stringify({
    compilerOptions: {
      strict: true, noEmit: true, skipLibCheck: false, types: [], module: 'nodenext', target: 'es2022',
      lib: ['es2022', 'dom'],
    },
    files: ['use.ts'],
  }));
  const tsc = fileURLToPath(new URL('node_modules/typescript/bin/tsc', root));
  const run = spawnSync(process.execPath, [tsc, '-p', dir], { encoding: 'utf8' });
  assert.equal(run.status, 0, run.stdout);
});

test('every source file has the MIT header', () => {
  const walk = (dir) => readdirSync(new URL(dir, root), { withFileTypes: true }).flatMap((entry) =>
    entry.isDirectory() ? walk(`${dir}${entry.name}/`) : [`${dir}${entry.name}`]);
  const files = [...walk('src/'), ...walk('test/'), ...walk('../spec/generators/v2/'),
    '../spec/tools/make-webhook-vectors.php'].filter((file) => /\.(ts|mjs|php)$/.test(file));
  for (const file of files) assert.match(read(file).slice(0, 300), /MIT License/, file);
});
