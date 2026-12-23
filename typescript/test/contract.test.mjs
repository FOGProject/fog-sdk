// MIT License
// Copyright (c) 2026 FOG Project

import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';
import { test } from 'node:test';

test('every contract rule has a test that names it', () => {
  const contract = readFileSync(new URL('../../docs/v2-client-contract.md', import.meta.url), 'utf8');
  const rules = [...contract.matchAll(/^- \*\*([A-Z]{2}-\d+)\*\*/gm)].map((match) => match[1]);
  assert.ok(rules.length > 40, `only ${rules.length} rules read`);
  const here = new URL('.', import.meta.url);
  const named = new Set(readdirSync(here)
    .filter((file) => file.endsWith('.test.mjs'))
    .flatMap((file) => [...readFileSync(new URL(file, here), 'utf8').matchAll(/^\s*test\(\s*['`]([A-Z]{2}-\d+) /gm)])
    .map((match) => match[1]));
  assert.deepEqual(rules.filter((rule) => !named.has(rule)), []);
});
