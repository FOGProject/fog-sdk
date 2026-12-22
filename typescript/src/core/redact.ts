// MIT License
// Copyright (c) 2026 FOG Project
//
// Keeps secrets out of errors.

/** A credential gives the secrets a server could echo, by this key. */
export const SECRETS = Symbol('fog.secrets');

const escaped = (text: string): string => text.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

// Hex digits match in any letter case.
const hex = (text: string): string => escaped(text).replace(/[a-f]/g, (c) => `[${c}${c.toUpperCase()}]`);

// Every way a server can write one character: as it is, escaped in JSON, or
// encoded in a URL or a form.
const spellings = (character: string): string => {
  const units = Array.from({ length: character.length }, (_, i) => character.charCodeAt(i));
  return `(?:${[
    escaped(character),
    escaped(JSON.stringify(character).slice(1, -1)),
    ...(character === '/' ? ['\\\\/'] : []),
    ...(character === ' ' ? ['\\+'] : []),
    `\\\\u${units.map((unit) => hex(unit.toString(16).padStart(4, '0'))).join('\\\\u')}`,
    [...Buffer.from(character)].map((byte) => `%${hex(byte.toString(16).padStart(2, '0'))}`).join(''),
  ].join('|')})`;
};

// One pass, so nothing is replaced inside a replacement.
export const redact = (text: string, secrets: readonly string[]): string => {
  // The longest first, so a short one cannot cut a long one in two.
  const all = [...new Set(secrets)].filter(Boolean).sort((a, b) => b.length - a.length);
  return all.length ? text.replace(new RegExp(all.map((secret) => [...secret].map(spellings).join('')).join('|'), 'g'), '[redacted]') : text;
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
