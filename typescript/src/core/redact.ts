// MIT License
// Copyright (c) 2026 FOG Project
//
// Keeps secrets out of errors.

/** A credential gives the secrets a server could echo, by this key. */
export const SECRETS = Symbol('fog.secrets');

// Every way a server can write one character: as it is, escaped in JSON, or
// encoded in a URL or a form. The folded forms hold hex digits, in any case.
interface Spellings {
  exact: string[];
  folded: string[];
}

const spellings = (character: string): Spellings => {
  const units = Array.from({ length: character.length }, (_, i) => character.charCodeAt(i));
  return {
    exact: [...new Set([
      character,
      JSON.stringify(character).slice(1, -1),
      ...(character === '/' ? ['\\/'] : []),
      ...(character === ' ' ? ['+'] : []),
    ])],
    folded: [
      units.map((unit) => `\\u${unit.toString(16).padStart(4, '0')}`).join(''),
      [...Buffer.from(character)].map((byte) => `%${byte.toString(16).padStart(2, '0')}`).join(''),
    ],
  };
};

// Where a secret that starts at `start` ends, or -1. It follows every spelling
// at once, so it never goes back.
const endOf = (text: string, start: number, secret: readonly Spellings[]): number => {
  let places = [start];
  for (const { exact, folded } of secret) {
    const next = new Set<number>();
    for (const at of places) {
      for (const form of exact) if (text.startsWith(form, at)) next.add(at + form.length);
      // Each starts with \ or %, so the slice is taken only there.
      if (text[at] !== '\\' && text[at] !== '%') continue;
      for (const form of folded) {
        if (text.slice(at, at + form.length).toLowerCase() === form) next.add(at + form.length);
      }
    }
    if (!next.size) return -1;
    places = [...next];
  }
  return places.reduce((longest, at) => Math.max(longest, at));
};

// Not one regular expression of the secrets: the engine refuses one for a long
// token, and its error holds the pattern.
const replaced = (text: string, secrets: readonly string[]): string => {
  const known = new Map<string, Spellings>();
  const spelled = (character: string): Spellings => {
    let found = known.get(character);
    if (!found) known.set(character, (found = spellings(character)));
    return found;
  };
  // The longest first, so a short one cannot cut a long one in two.
  const all = [...new Set(secrets)].filter(Boolean).sort((a, b) => b.length - a.length)
    .map((secret) => [...secret].map(spelled));
  if (!all.length) return text;
  // What a secret can start with in the text.
  const starts = new Set(['\\', '%']);
  for (const [first] of all) for (const form of first!.exact) starts.add(form[0]!);
  let out = '';
  let kept = 0;
  for (let at = 0; at < text.length; at += 1) {
    if (!starts.has(text[at]!)) continue;
    for (const secret of all) {
      const end = endOf(text, at, secret);
      if (end < 0) continue;
      out += `${text.slice(kept, at)}[redacted]`;
      kept = end;
      at = end - 1;
      break;
    }
  }
  return out + text.slice(kept);
};

/** In one pass, so nothing is replaced inside a replacement. It never throws. */
export const redact = (text: string, secrets: readonly string[]): string => {
  try {
    return replaced(text, secrets);
  } catch {
    return '[redacted]';
  }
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
