// MIT License
// Copyright (c) 2026 FOG Project
//
// Makes AutoRest about eight times faster on our document. The output is the same,
// byte for byte. Invoke-FogApiGeneration.ps1 loads this file into each Node
// process of the run, and it changes the source text of three modules as they load.
//
// Each edit replaces work that grows with the square of the size of the document.
// After an upgrade of AutoRest, an edit that finds no text does nothing: the run
// is slow again, but it is not wrong.
'use strict';

const Module = require('module');

const edits = [
    // js-yaml: it searched the list of all earlier objects for each object. One edit
    // for the whole block, because a part of it would give a wrong result.
    [`index = objects.indexOf(object);
    if (index !== -1) {
      if (duplicatesIndexes.indexOf(index) === -1) {
        duplicatesIndexes.push(index);
      }
    } else {
      objects.push(object);
`,
        `var seen = objects.seen || (objects.seen = new Map());
    var found = duplicatesIndexes.seen || (duplicatesIndexes.seen = new Set());
    index = seen.has(object) ? seen.get(object) : -1;
    if (index !== -1) {
      if (!found.has(index)) {
        found.add(index);
        duplicatesIndexes.push(index);
      }
    } else {
      seen.set(object, objects.length);
      objects.push(object);
`],
    // vscode-jsonrpc: it copied all of a message again for each chunk of it.
    ['this.buffer = Buffer.concat([this.buffer.slice(0, this.index), toAppend], newSize);',
        'this.buffer = Buffer.concat([this.buffer.slice(0, this.index), toAppend], 2 * newSize);'],
    ['this.buffer.copy(this.buffer, 0, nextStart);',
        'this.buffer = this.buffer.slice(nextStart);'],
    // codegen-csharp: it wrote the text of all earlier methods for each method. That
    // text holds the name of the method, so two names that differ are enough.
    ['if (method.interfaceDeclaration === eachMethod.interfaceDeclaration) {',
        'if (method.name === eachMethod.name && method.interfaceDeclaration === eachMethod.interfaceDeclaration) {'],
];

const compile = Module.prototype._compile;
Module.prototype._compile = function (text, ...rest) {
    for (const [from, to] of edits) {
        text = text.replaceAll(from, () => to);
    }
    return compile.call(this, text, ...rest);
};
