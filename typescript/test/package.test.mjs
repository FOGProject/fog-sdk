// MIT License
// Copyright (c) 2026 FOG Project

import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { VERSION } from '../dist/index.js';

const root = new URL('..', import.meta.url);
const read = (path) => readFileSync(new URL(path, root), 'utf8');
const manifest = JSON.parse(read('package.json'));

test('PK-1 the version is the SDK\'s own and is a prerelease', () => {
  assert.equal(VERSION, manifest.version);
  assert.match(manifest.version, /^0\.\d+\.\d+-preview\.\d+$/);
  assert.equal(manifest.publishConfig.tag, 'preview');
});

test('PK-2 the package text says preview', () => {
  assert.match(manifest.description, /preview/i);
  assert.match(read('README.md'), /preview/i);
});

test('PK-2 the first import warns once, and can be silenced', () => {
  const script = "await import('./dist/index.js'); await import('./dist/index.js');";
  const stderr = (silence) => {
    const env = { ...process.env, ...(silence ? { FOG_SDK_SILENCE_PREVIEW: '1' } : {}) };
    if (!silence) delete env.FOG_SDK_SILENCE_PREVIEW;
    return spawnSync(process.execPath, ['--input-type=module', '-e', script],
      { cwd: fileURLToPath(root), env, encoding: 'utf8' }).stderr;
  };
  assert.equal(stderr(false).match(/FogPreviewWarning/g).length, 1);
  assert.equal(stderr(true), '');
});

test('PK-3 the package ships its types', () => {
  assert.equal(manifest.types, './dist/index.d.ts');
  assert.deepEqual(manifest.files, ['dist']);
  for (const file of ['dist/index.d.ts', 'dist/generated/types.d.ts', 'dist/generated/resources.d.ts']) {
    assert.ok(existsSync(new URL(file, root)), file);
  }
});

test('the package has no runtime dependency', () => {
  assert.equal(manifest.dependencies, undefined);
  assert.equal(manifest.peerDependenciesMeta.undici.optional, true);
});

test('every source file has the MIT header', () => {
  const walk = (dir) => readdirSync(new URL(dir, root), { withFileTypes: true }).flatMap((entry) =>
    entry.isDirectory() ? walk(`${dir}${entry.name}/`) : [`${dir}${entry.name}`]);
  const files = [...walk('src/'), ...walk('test/'), ...walk('../spec/generators/v2/'),
    '../spec/tools/make-webhook-vectors.php'].filter((file) => /\.(ts|mjs|php)$/.test(file));
  for (const file of files) assert.match(read(file).slice(0, 300), /MIT License/, file);
});
