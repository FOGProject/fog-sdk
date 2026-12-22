// MIT License
// Copyright (c) 2026 FOG Project
//
// Checks on what a caller gives, and one hook they all share.

import { rules } from '../generated/rules.js';
import { FogError } from './errors.js';

const refuse = (name: string, what: string): never => {
  throw new FogError(`${name} must be ${what}.`);
};

/** A number that is set must be finite and 0 or more. */
export const checkNumber = (name: string, value: number | undefined): void => {
  if (value !== undefined && !(Number.isFinite(value) && value >= 0)) refuse(name, 'a number that is 0 or more');
};

/** A count that is set must be a whole number, 0 or more. */
export const checkCount = (name: string, value: number | undefined): void => {
  if (value !== undefined && !(Number.isInteger(value) && value >= 0)) refuse(name, 'a whole number that is 0 or more');
};

/** A timeout that is set must be above 0, and small enough for a timer. */
export const checkTimeout = (name: string, value: number | undefined): void => {
  if (value !== undefined && !(value > 0 && value <= rules.maxTimeoutSeconds)) {
    refuse(name, `a number above 0 and at most ${rules.maxTimeoutSeconds} seconds`);
  }
};

const binary = (value: unknown): boolean =>
  value instanceof Blob || value instanceof FormData || value instanceof URLSearchParams ||
  value instanceof ArrayBuffer || ArrayBuffer.isView(value);

// JSON writes a Map, a Set or a RegExp as {}, and leaves a function out.
const unwritable = (value: unknown): boolean =>
  ['function', 'symbol', 'bigint'].includes(typeof value) ||
  (value !== null && typeof value === 'object' && !Array.isArray(value) &&
    Object.prototype.toString.call(value) !== '[object Object]');

/** JSON of a request body. What JSON cannot carry raises, it is never changed. */
export const jsonBody = (body: unknown): string => {
  let text: string | undefined;
  try {
    text = JSON.stringify(body, function (this: Record<string, unknown>, name: string, value: unknown) {
      // `this[name]` is the value before toJSON, which would turn a Buffer into numbers.
      if (binary(this[name]) || binary(value)) throw new FogError('A binary value cannot be sent as JSON.');
      if (typeof value === 'number' && !Number.isFinite(value)) {
        throw new FogError('NaN and Infinity cannot be sent as JSON.');
      }
      if (unwritable(value)) throw new FogError('The body holds a value that cannot be written as JSON.');
      return value;
    });
  } catch (cause) {
    if (cause instanceof FogError) throw cause;
    throw new FogError('The body cannot be written as JSON.', { cause });
  }
  if (text === undefined) throw new FogError('The body cannot be written as JSON.');
  return text;
};

/** A token, a client id or a secret must be a string that is not empty. */
export const checkText = (name: string, value: unknown): void => {
  if (typeof value !== 'string' || !value) refuse(name, 'a string that is not empty');
};

/**
 * What Node's inspect() shows for a class. Set on the prototype, so the
 * published types do not need Node's.
 */
export const inspectAs = <T>(target: { prototype: T }, show: (self: T) => string): void => {
  Object.defineProperty(target.prototype as object, Symbol.for('nodejs.util.inspect.custom'), {
    value(this: T) {
      return show(this);
    },
  });
};

export const plain = (value: unknown): value is Record<string, unknown> =>
  value !== null && typeof value === 'object' &&
  [Object.prototype, null].includes(Object.getPrototypeOf(value) as object | null);
