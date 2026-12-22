// MIT License
// Copyright (c) 2026 FOG Project

import { FogError } from './errors.js';

/** A number that is set must be finite and 0 or more. */
export const checkNumber = (name: string, value: number | undefined): void => {
  if (value !== undefined && !(Number.isFinite(value) && value >= 0)) {
    throw new FogError(`${name} must be a number that is 0 or more.`);
  }
};
