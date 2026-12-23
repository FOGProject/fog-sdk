// MIT License
// Copyright (c) 2026 FOG Project

import { errorFamilies, errorStatuses } from '../generated/rules.js';
import type { ProblemCode, ProblemField } from '../generated/types.js';
import { redact, redactCutEnd, redactValue } from './redact.js';

/** Base of every error this package raises. */
export class FogError extends Error {
  /** The Idempotency-Key of the POST that failed. Send it again to resume. */
  idempotencyKey?: string;

  constructor(message: string, options?: { cause?: unknown }) {
    super(message, options);
    this.name = new.target.name;
  }
}

/** There was no answer, or one the client refuses to follow. */
export class FogConnectionError extends FogError {}

/** There was no answer in time. */
export class FogTimeoutError extends FogConnectionError {}

export interface ApiErrorFields {
  status: number;
  code: ProblemCode;
  title: string;
  detail: string;
  errors: ProblemField[];
  requestId: string | undefined;
  /** Seconds, from Retry-After. */
  retryAfter: number | undefined;
  /** The answer's headers, with the secrets removed. */
  headers: Headers;
  /** The raw body, with the secrets removed. */
  body: string;
}

/** The server, or something in front of it, answered with an error. */
export class FogApiError extends FogError {
  readonly status: number;
  readonly code: ProblemCode;
  readonly title: string;
  readonly detail: string;
  readonly errors: ProblemField[];
  readonly requestId: string | undefined;
  readonly retryAfter: number | undefined;
  readonly headers: Headers;
  readonly body: string;
  /** @internal An earlier attempt got no answer, so it may have been applied. */
  answerLost?: boolean;

  constructor(fields: ApiErrorFields) {
    const what = fields.code ? `${fields.status} ${fields.code}` : `${fields.status}`;
    super(fields.detail || fields.title ? `${what}: ${fields.detail || fields.title}` : what);
    this.status = fields.status;
    this.code = fields.code;
    this.title = fields.title;
    this.detail = fields.detail;
    this.errors = fields.errors;
    this.requestId = fields.requestId;
    this.retryAfter = fields.retryAfter;
    this.headers = fields.headers;
    this.body = fields.body;
  }
}

export class FogAuthenticationError extends FogApiError {}
export class FogPermissionError extends FogApiError {}
export class FogNotFoundError extends FogApiError {}
export class FogValidationError extends FogApiError {}
export class FogPreconditionFailedError extends FogApiError {}
export class FogConflictError extends FogApiError {}
export class FogIdempotencyError extends FogApiError {}
export class FogRateLimitError extends FogApiError {}
export class FogServerError extends FogApiError {}
export class FogRequestError extends FogApiError {}
export class FogPluginError extends FogApiError {}

export type WebhookFailure = 'headers' | 'secret' | 'timestamp' | 'signature' | 'body';

/** A webhook did not pass the check. */
export class FogWebhookSignatureError extends FogError {
  constructor(readonly reason: WebhookFailure, message: string) {
    super(message);
  }
}

const classes = {
  FogAuthenticationError,
  FogPermissionError,
  FogNotFoundError,
  FogValidationError,
  FogPreconditionFailedError,
  FogConflictError,
  FogIdempotencyError,
  FogRateLimitError,
  FogServerError,
  FogRequestError,
  FogPluginError,
};

const matches = (pattern: string, code: string): boolean => {
  if (pattern.startsWith('*')) return code.endsWith(pattern.slice(1));
  if (pattern.endsWith('*')) return code.startsWith(pattern.slice(0, -1));
  return code === pattern;
};

const byStatus = (status: number): typeof FogApiError => {
  const map: Record<string, keyof typeof classes> = errorStatuses;
  const name = map[String(status)] ?? map[`${Math.floor(status / 100)}xx`];
  return name ? classes[name] : FogApiError;
};

export const errorClass = (status: number, code: string): typeof FogApiError => {
  const family = errorFamilies.find(
    (entry) => matches(entry.match, code) && (!('status' in entry) || entry.status === status));
  return family ? classes[family.class] : byStatus(status);
};

const HTTP_DATE =
  /^(Mon|Tue|Wed|Thu|Fri|Sat|Sun), \d{2} (Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) \d{4} \d{2}:\d{2}:\d{2} GMT$/;

/**
 * Seconds from a Retry-After header: digits, or an HTTP date that is still to
 * come. Anything else gives nothing, and the client uses its own wait.
 * `now` is in milliseconds.
 */
export const retryAfterSeconds = (value: string | null, now: number): number | undefined => {
  if (value === null) return undefined;
  if (/^\d+$/.test(value)) return Number(value);
  if (!HTTP_DATE.test(value)) return undefined;
  const date = Date.parse(value);
  return date > now ? (date - now) / 1000 : undefined;
};

// The answer with the secrets gone, from the text and then from what it parses
// to: a body can spell a secret so that only parsing shows it.
// A body that was cut off is not parsed: it stays raw text, with no code.
const clean = (answered: Headers, raw: string, secrets: readonly string[], cut = false) => {
  const headers = new Headers();
  answered.forEach((value, name) => headers.append(name, redact(value, secrets)));
  let body = redact(raw, secrets);
  if (cut) body = redactCutEnd(body, secrets);
  let problem: Record<string, unknown> = {};
  let parsed: unknown;
  try {
    if (!cut) parsed = JSON.parse(body);
  } catch {
    // A proxy's HTML page, or nothing: the status decides.
  }
  if (parsed !== null && typeof parsed === 'object') {
    try {
      problem = redactValue(parsed, secrets) as Record<string, unknown>;
      if (JSON.stringify(problem) !== JSON.stringify(parsed)) body = JSON.stringify(problem);
    } catch {
      // Too deep to walk: what cannot be checked is not kept.
      problem = {};
      body = '[redacted]';
    }
  }
  const text = (name: string): string => (typeof problem[name] === 'string' ? (problem[name] as string) : '');
  return { headers, body, problem, text };
};

/**
 * Builds the error for an answer. Never fails on a body it cannot read.
 * `now` is in milliseconds.
 */
export const apiError = (
  status: number,
  answered: Headers,
  raw: string,
  now: number,
  secrets: readonly string[] = [],
  cut = false,
): FogApiError => {
  const { headers, body, problem, text } = clean(answered, raw, secrets, cut);
  const instance = /^urn:fog:request:(.+)$/.exec(text('instance'));
  const code = text('code');
  const Class = errorClass(status, code);
  return new Class({
    status,
    code,
    title: text('title'),
    detail: text('detail'),
    errors: Array.isArray(problem.errors) ? (problem.errors as ProblemField[]) : [],
    requestId: headers.get('FOG-Request-Id') ?? instance?.[1],
    retryAfter: retryAfterSeconds(headers.get('Retry-After'), now),
    headers,
    body,
  });
};

/** The error of a token endpoint: RFC 6749, or a problem document. */
export const tokenError = (
  status: number,
  answered: Headers,
  raw: string,
  now: number,
  secrets: readonly string[] = [],
  cut = false,
): FogApiError => {
  // Only a 200 is a success. Another 2xx may hold a token, so its body is not kept.
  const kept = status < 300 ? '' : raw;
  const { headers, body, problem, text } = clean(answered, kept, secrets, cut);
  if (typeof problem.error !== 'string') return apiError(status, answered, kept, now, secrets, cut);
  return new FogAuthenticationError({
    status,
    code: text('error'),
    title: text('error'),
    detail: text('error_description'),
    errors: [],
    requestId: headers.get('FOG-Request-Id') ?? undefined,
    retryAfter: retryAfterSeconds(headers.get('Retry-After'), now),
    headers,
    body,
  });
};
