// MIT License
// Copyright (c) 2026 FOG Project

import { errorFamilies } from '../generated/rules.js';
import type { ProblemCode, ProblemField } from '../generated/types.js';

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
  /** The answer's headers, with the request's token removed. */
  headers: Headers;
  /** The raw body, with the request's token removed. */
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
  switch (status) {
    case 401:
      return FogAuthenticationError;
    case 403:
      return FogPermissionError;
    case 404:
      return FogNotFoundError;
    case 409:
      return FogConflictError;
    case 412:
      return FogPreconditionFailedError;
    case 422:
      return FogValidationError;
    case 429:
      return FogRateLimitError;
    default:
      if (status >= 500) return FogServerError;
      return status >= 400 ? FogRequestError : FogApiError;
  }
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

// The token as it is, and as a JSON body may spell it.
const redacted = (text: string, secret: string): string =>
  [JSON.stringify(secret).slice(1, -1), secret.replaceAll('/', '\\/'), secret]
    .reduce((out, spelling) => out.replaceAll(spelling, '[redacted]'), text);

/** Builds the error for an answer. Never fails on a body it cannot read. */
export const apiError = (
  status: number,
  answered: Headers,
  raw: string,
  now: number,
  secret?: string,
): FogApiError => {
  let headers = answered;
  if (secret) {
    headers = new Headers();
    const copy = headers;
    answered.forEach((value, name) => copy.append(name, redacted(value, secret)));
  }
  const body = secret ? redacted(raw, secret) : raw;
  let problem: Record<string, unknown> = {};
  try {
    const parsed: unknown = JSON.parse(body);
    if (parsed !== null && typeof parsed === 'object') problem = parsed as Record<string, unknown>;
  } catch {
    // A proxy's HTML page, or nothing: the status decides.
  }
  const text = (name: string): string => (typeof problem[name] === 'string' ? (problem[name] as string) : '');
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
