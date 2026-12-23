#!/usr/bin/env node
// MIT License
// Copyright (c) 2026 FOG Project
//
// node spec/generators/v2/generate.mjs [--lang ts|py] [--check]

import { mkdir, readdir, readFile, unlink, writeFile } from 'node:fs/promises';
import { dirname, join, relative } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import * as py from './emit-py.mjs';
import * as ts from './emit-ts.mjs';
import { read } from './reader.mjs';

export const emitters = { ts, py };
const root = join(dirname(fileURLToPath(import.meta.url)), '../../..');

const existing = async (directory) => {
  try {
    // Files only: Python leaves its __pycache__ here.
    return (await readdir(directory, { withFileTypes: true })).filter((e) => e.isFile()).map((e) => e.name);
  } catch (error) {
    if (error.code === 'ENOENT') return [];
    throw error;
  }
};

// Returns the files that differ from what the document gives now. Without
// `check` it also writes them.
export async function generate({ document, config, directory, emitter, check }) {
  const files = emitter.emit(read(document, config));
  const differing = [];
  for (const [name, text] of files) {
    let current = null;
    try {
      current = await readFile(join(directory, name), 'utf8');
    } catch (error) {
      if (error.code !== 'ENOENT') throw error;
    }
    if (current === text) continue;
    differing.push(name);
    if (!check) {
      await mkdir(directory, { recursive: true });
      await writeFile(join(directory, name), text);
    }
  }
  // A generated file that is no longer produced is stale.
  for (const name of await existing(directory)) {
    if (files.has(name)) continue;
    const text = await readFile(join(directory, name), 'utf8');
    if (!text.startsWith(emitter.header)) continue;
    differing.push(name);
    if (!check) await unlink(join(directory, name));
  }
  return differing.sort();
}

async function main(argv) {
  let check = false;
  let languages = Object.keys(emitters);
  for (let i = 0; i < argv.length; i += 1) {
    if (argv[i] === '--check') check = true;
    else if (argv[i] === '--lang' && emitters[argv[i + 1]]) languages = [argv[++i]];
    else throw new Error(`usage: generate.mjs [--lang ${Object.keys(emitters).join('|')}] [--check]`);
  }
  const json = async (path) => JSON.parse(await readFile(join(root, path), 'utf8'));
  const document = await json('spec/openapi/fog-v2.json');
  const config = await json('spec/generators/v2.config.json');
  let stale = 0;
  for (const language of languages) {
    const emitter = emitters[language];
    const directory = join(root, emitter.outputDirectory);
    for (const name of await generate({ document, config, directory, emitter, check })) {
      stale += 1;
      console.log(`${check ? 'differs' : 'wrote'}: ${relative(root, join(directory, name))}`);
    }
  }
  if (check && stale) process.exitCode = 1;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main(process.argv.slice(2)).catch((error) => {
    console.error(error.message);
    process.exitCode = 2;
  });
}
