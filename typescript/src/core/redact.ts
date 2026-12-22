// MIT License
// Copyright (c) 2026 FOG Project
//
// Keeps secrets out of errors.

/** A credential gives the secrets a server could echo, by this key. */
export const SECRETS = Symbol('fog.secrets');

// As it is, as a JSON body may spell it, and as a form spells it.
const spellings = (secret: string): string[] => [
  JSON.stringify(secret).slice(1, -1),
  secret.replaceAll('/', '\\/'),
  new URLSearchParams({ v: secret }).toString().slice(2),
  secret,
];

export const redact = (text: string, secrets: readonly string[]): string =>
  secrets
    .filter(Boolean)
    .flatMap(spellings)
    .reduce((out, spelling) => out.replaceAll(spelling, '[redacted]'), text);

/** The same for every string in a parsed JSON value, names included. */
export const redactValue = (value: unknown, secrets: readonly string[]): unknown => {
  if (typeof value === 'string') return redact(value, secrets);
  if (Array.isArray(value)) return value.map((entry) => redactValue(entry, secrets));
  if (value === null || typeof value !== 'object') return value;
  return Object.fromEntries(
    Object.entries(value).map(([name, entry]) => [redact(name, secrets), redactValue(entry, secrets)]));
};
