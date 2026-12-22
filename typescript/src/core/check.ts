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

/** JSON of a request body. What JSON cannot carry raises, it is never changed. */
export const jsonBody = (body: unknown): string =>
  JSON.stringify(body, function (this: Record<string, unknown>, name: string, value: unknown) {
    // `this[name]` is the value before toJSON, which would turn a Buffer into numbers.
    if (binary(this[name]) || binary(value)) throw new FogError('A binary value cannot be sent as JSON.');
    if (typeof value === 'number' && !Number.isFinite(value)) {
      throw new FogError('NaN and Infinity cannot be sent as JSON.');
    }
    return value;
  });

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
