// MIT License
// Copyright (c) 2026 FOG Project

// package.json is the one place that holds the version. This writes it into the
// source before the compiler runs.
import { readFileSync, writeFileSync } from 'node:fs';

const { version } = JSON.parse(readFileSync(new URL('../package.json', import.meta.url), 'utf8'));
writeFileSync(new URL('../src/core/version.gen.ts', import.meta.url),
  '// MIT License\n// Copyright (c) 2026 FOG Project\n\n'
  + '// Written by scripts/version.mjs from package.json. Not in git.\n'
  + `export const VERSION = '${version}';\n`);
