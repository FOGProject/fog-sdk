#!/usr/bin/env node
// MIT License
// Copyright (c) 2026 FOG Project
//
// node spec/generators/v2/generate.mjs [--lang ts|py|ps] [--check]

import { mkdir, readdir, readFile, writeFile } from 'node:fs/promises';
import { dirname, join, relative, sep } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import * as ps from './emit-ps.mjs';
import * as py from './emit-py.mjs';
import * as ts from './emit-ts.mjs';
import { read } from './reader.mjs';

export const emitters = { ts, py, ps };
const root = join(dirname(fileURLToPath(import.meta.url)), '../../..');

// Every file of the directory and below it. Python leaves its __pycache__ here.
const existing = async (directory) => {
  try {
    return (await readdir(directory, { withFileTypes: true, recursive: true }))
      .filter((entry) => entry.isFile())
      .map((entry) => relative(directory, join(entry.parentPath, entry.name)))
      .filter((name) => !name.split(sep).includes('__pycache__'));
  } catch (error) {
    if (error.code === 'ENOENT') return [];
    throw error;
  }
};

// Returns the files that differ from what the document gives now, a file the
// generator does not write included. Without `check` it also writes them. It
// removes nothing: a file that is not its own may be someone's work.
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
  for (const name of await existing(directory)) if (!files.has(name)) differing.push(name);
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
    const differing = await generate({ document, config, directory, emitter, check });
    // What still differs after writing is a file the generator does not write.
    const left = check ? differing : await generate({ document, config, directory, emitter, check: true });
    stale += left.length;
    for (const name of differing) {
      const what = check ? 'differs' : left.includes(name) ? 'not generated, remove it' : 'wrote';
      console.log(`${what}: ${relative(root, join(directory, name))}`);
    }
  }
  if (stale) process.exitCode = 1;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main(process.argv.slice(2)).catch((error) => {
    console.error(error.message);
    process.exitCode = 2;
  });
}
