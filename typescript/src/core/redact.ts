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

// %2F and %2f are the same, and so are the three spellings of a space in a form.
const pattern = (spelling: string): string => {
  const either = (digit: string) => `[${digit.toLowerCase()}${digit.toUpperCase()}]`;
  let source = spelling
    .replace(/[.*+?^${}()|[\]\\]/g, '\\$&')
    .replace(/%([0-9A-Fa-f])([0-9A-Fa-f])/g, (_, a: string, b: string) => `%${either(a)}${either(b)}`);
  if (/%|\\\+/.test(source)) source = source.replaceAll('\\+', '(?:\\+| |%20)');
  return source;
};

// One pass, so nothing is replaced inside a replacement.
export const redact = (text: string, secrets: readonly string[]): string => {
  // The longest first, so a short one cannot cut a long one in two.
  const all = secrets.filter(Boolean).flatMap(spellings).sort((a, b) => b.length - a.length);
  return all.length ? text.replace(new RegExp(all.map(pattern).join('|'), 'g'), '[redacted]') : text;
};

const FORM_SECRETS = ['client_secret', 'refresh_token', 'assertion'];

const formDecoded = (value: string): string => new URLSearchParams(`v=${value}`).get('v') ?? '';

/**
 * What a token request sends that an answer must not repeat: the Authorization
 * value, the Basic password and the secrets of the form body.
 */
export const sentSecrets = (headers: Headers, body: string): string[] => {
  const out: string[] = [];
  const authorization = headers.get('authorization');
  if (authorization) {
    const [scheme, value = ''] = authorization.split(/ +(.*)/s);
    out.push(authorization, value);
    if (scheme!.toLowerCase() === 'basic') {
      const pair = Buffer.from(value, 'base64').toString();
      const password = pair.includes(':') ? pair.slice(pair.indexOf(':') + 1) : '';
      out.push(password, formDecoded(password));
    }
  }
  for (const part of body.split('&')) {
    const equals = part.indexOf('=');
    if (equals < 0 || !FORM_SECRETS.includes(formDecoded(part.slice(0, equals)))) continue;
    const value = part.slice(equals + 1);
    out.push(value, formDecoded(value));
  }
  return out;
};

/** The same for every string in a parsed JSON value, names included. */
export const redactValue = (value: unknown, secrets: readonly string[]): unknown => {
  if (typeof value === 'string') return redact(value, secrets);
  if (Array.isArray(value)) return value.map((entry) => redactValue(entry, secrets));
  if (value === null || typeof value !== 'object') return value;
  return Object.fromEntries(
    Object.entries(value).map(([name, entry]) => [redact(name, secrets), redactValue(entry, secrets)]));
};
