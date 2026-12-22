// MIT License
// Copyright (c) 2026 FOG Project
//
// One request: credentials, retries, timeouts and errors.

import { randomUUID } from 'node:crypto';
import { inspect } from 'node:util';
import { retryRules } from '../generated/rules.js';
import type { Credential, TokenContext } from './credentials.js';
import { createFetch, type Fetch, type TrustOptions } from './dispatcher.js';
import {
  apiError, FogApiError, FogConnectionError, FogError, FogTimeoutError,
} from './errors.js';
import { userAgent } from './version.js';

export interface Clock {
  now(): number;
  sleep(ms: number, signal?: AbortSignal): Promise<void>;
  /** Calls `fire` after `ms`; the result cancels it. */
  timer(ms: number, fire: () => void): () => void;
}

export const systemClock: Clock = {
  now: () => Date.now(),
  sleep: (ms, signal) =>
    new Promise((resolve, reject) => {
      if (signal?.aborted) return reject(signal.reason);
      const abort = () => {
        clearTimeout(timer);
        reject(signal?.reason);
      };
      const timer = setTimeout(() => {
        signal?.removeEventListener('abort', abort);
        resolve();
      }, ms);
      signal?.addEventListener('abort', abort, { once: true });
    }),
  timer: (ms, fire) => {
    const timer = setTimeout(fire, ms);
    return () => clearTimeout(timer);
  },
};

export interface TransportOptions extends TrustOptions {
  /** The FOG web root, such as https://fog.example.com/fog */
  baseUrl: string;
  credential: Credential;
  /** Milliseconds for one attempt. */
  timeout?: number;
  retry?: { maxRetries?: number };
  appId?: string;
  allowHttp?: boolean;
  /** For tests. */
  clock?: Clock;
  /** For tests. */
  random?: () => number;
}

/** Options every call takes. */
export interface CallOptions {
  timeout?: number;
  retries?: number;
  headers?: Record<string, string>;
  signal?: AbortSignal;
}

export interface PostOptions {
  /** A key of your own, or false to send none. A POST without one is never retried. */
  idempotencyKey?: string | false;
}

export interface SendOptions extends CallOptions, PostOptions {
  query?: URLSearchParams;
  /** Sent as JSON. */
  body?: unknown;
  /** Sent as multipart/form-data. */
  form?: Record<string, unknown>;
  ifMatch?: string;
  ifNoneMatch?: string;
}

export interface Answer {
  status: number;
  headers: Headers;
  text: string;
}

const REJECTED_TOKEN = ['auth.token_expired', 'auth.token_revoked', 'auth.token_invalid'];
const MAX_RETRY_AFTER = 120;

// Header values are checked here, so no error message ever repeats one.
const headerSet = (entries: Array<[string, string]>): Headers => {
  const headers = new Headers();
  for (const [name, value] of entries) {
    try {
      headers.set(name, value);
    } catch {
      throw new FogError(`The value or the name of the header "${name.replace(/[^\w-]/g, '?')}" is not valid.`);
    }
  }
  return headers;
};

const multipart = async (
  fields: Record<string, unknown>,
): Promise<{ bytes: Uint8Array<ArrayBuffer>; type: string }> => {
  const form = new FormData();
  for (const [name, value] of Object.entries(fields)) {
    for (const part of [value].flat()) {
      if (part instanceof Blob) form.append(name, part);
      else if (typeof part === 'object' && part !== null && (part as { data?: unknown }).data instanceof Blob) {
        const file = part as { name: string; data: Blob };
        form.append(name, file.data, file.name);
      } else if (part !== undefined) form.append(name, String(part));
    }
  }
  // Serialized once, so every attempt sends the same boundary and bytes.
  const response = new Response(form);
  return {
    bytes: new Uint8Array(await response.arrayBuffer()),
    type: response.headers.get('content-type') ?? 'multipart/form-data',
  };
};

export class Transport {
  readonly root: string;
  readonly timeout: number;
  readonly maxRetries: number;
  readonly userAgent: string;
  readonly #credential: Credential;
  readonly #fetch: Fetch;
  readonly #clock: Clock;
  readonly #random: () => number;

  constructor(options: TransportOptions) {
    let url: URL;
    try {
      url = new URL(options.baseUrl);
    } catch {
      throw new FogError('baseUrl is not a URL.');
    }
    if (url.username || url.password || url.search || url.hash) {
      throw new FogError('baseUrl must not hold a user, a password, a query or a fragment.');
    }
    if (url.protocol !== 'https:' && !(url.protocol === 'http:' && options.allowHttp)) {
      throw new FogError('baseUrl must be https. Set allowHttp to use plain HTTP.');
    }
    this.root = url.href.replace(/\/+$/, '');
    this.timeout = options.timeout ?? 60_000;
    this.maxRetries = options.retry?.maxRetries ?? 2;
    this.userAgent = userAgent(options.appId);
    this.#credential = options.credential;
    this.#fetch = createFetch(options);
    this.#clock = options.clock ?? systemClock;
    this.#random = options.random ?? Math.random;
  }

  async send(method: string, path: string, options: SendOptions = {}): Promise<Answer> {
    // A path is appended to the base, so it can never name another host.
    if (!path.startsWith('/') || path.startsWith('//') || /[?#\\]/.test(path) || /(^|\/)(\.|%2e){1,2}(\/|$)/i.test(path)) {
      throw new FogError('A path starts with one "/" and holds no query, fragment or dot segment.');
    }
    const verb = method.toUpperCase();
    const query = options.query?.toString();
    const url = `${this.root}/api/v2${path}${query ? `?${query}` : ''}`;
    const entries: Array<[string, string]> = [['accept', 'application/json'], ['user-agent', this.userAgent]];

    let body: string | Uint8Array<ArrayBuffer> | undefined;
    if (options.form !== undefined) {
      const form = await multipart(options.form);
      body = form.bytes;
      entries.push(['content-type', form.type]);
    } else if (options.body !== undefined) {
      body = JSON.stringify(options.body);
      entries.push(['content-type', 'application/json']);
    }
    if (options.ifMatch !== undefined) entries.push(['if-match', options.ifMatch]);
    if (options.ifNoneMatch !== undefined) entries.push(['if-none-match', options.ifNoneMatch]);
    entries.push(...Object.entries(options.headers ?? {}));
    const base = headerSet(entries);
    if (verb === 'POST') {
      if (options.idempotencyKey === false) base.delete('idempotency-key');
      else if (options.idempotencyKey !== undefined) {
        base.set('idempotency-key', headerSet([['idempotency-key', options.idempotencyKey]]).get('idempotency-key')!);
      } else if (!base.has('idempotency-key')) base.set('idempotency-key', randomUUID());
    }
    const repeatable = verb !== 'POST' || base.has('idempotency-key');
    const retries = options.retries ?? this.maxRetries;
    const { signal } = options;

    let rejected: string | undefined;
    let replayed = false;
    let refused: FogApiError | undefined;
    for (let attempt = 0; ;) {
      signal?.throwIfAborted();
      // A failure here is the credential's own and is never retried.
      const token = await this.#token(rejected, signal);
      if (refused && token === rejected) throw refused;
      refused = undefined;
      if (!/^[\x21-\x7e]+$/.test(token)) {
        throw new FogError('The credential gave a token that cannot go in a header.');
      }
      const headers = new Headers(base);
      headers.set('authorization', `Bearer ${token}`);

      let answer: Answer;
      try {
        answer = await this.#once(url, { method: verb, headers, body }, options.timeout ?? this.timeout, signal);
      } catch (error) {
        signal?.throwIfAborted();
        if (!(error instanceof FogConnectionError) || !repeatable || attempt >= retries) throw error;
        await this.#clock.sleep(this.#backoff(attempt++), signal);
        continue;
      }
      this.#refuseRedirect(answer.status);
      if ((answer.status >= 200 && answer.status < 300) || answer.status === 304) return answer;

      const error = apiError(answer.status, answer.headers, answer.text, this.#clock.now());
      if (error.status === 401 && !replayed && repeatable && REJECTED_TOKEN.includes(error.code)) {
        replayed = true;
        rejected = token;
        refused = error;
        continue;
      }
      if (!this.#retryable(error) || !repeatable || attempt >= retries) throw error;
      if (error.retryAfter !== undefined && error.retryAfter > MAX_RETRY_AFTER) throw error;
      const wait = error.retryAfter === undefined ? this.#backoff(attempt) : error.retryAfter * 1000;
      attempt += 1;
      await this.#clock.sleep(wait, signal);
    }
  }

  #retryable(error: FogApiError): boolean {
    if ((retryRules.neverRetryCodes as readonly string[]).includes(error.code)) return false;
    return (retryRules.statuses as readonly number[]).includes(error.status) ||
      retryRules.retryCodes.some((rule) => rule.status === error.status && rule.code === error.code);
  }

  #backoff(attempt: number): number {
    return Math.min(0.5 * 2 ** attempt, 8) * (1 - 0.25 * this.#random()) * 1000;
  }

  #refuseRedirect(status: number): void {
    if (status >= 300 && status < 400 && status !== 304) {
      throw new FogConnectionError(
        `The server answered ${status}, a redirect. It is not followed: the token would go with it.`);
    }
  }

  async #token(rejected: string | undefined, signal?: AbortSignal): Promise<string> {
    const context: TokenContext = {
      ...(rejected === undefined ? {} : { rejected }),
      tokenUrl: `${this.root}/api/v1/oauth/token`,
      now: () => this.#clock.now(),
      // Other calls can share this request, so no caller's signal cancels it.
      post: async (url, headers, body) => {
        const answer = await this.#once(
          url,
          { method: 'POST', headers: headerSet([['user-agent', this.userAgent], ...Object.entries(headers)]), body },
          this.timeout);
        this.#refuseRedirect(answer.status);
        return answer;
      },
    };
    const token = this.#credential.getToken(context);
    if (!signal) return token;
    let abort = () => {};
    const aborted = new Promise<never>((_, reject) => {
      abort = () => reject(signal.reason);
      signal.addEventListener('abort', abort, { once: true });
    });
    try {
      return await Promise.race([token, aborted]);
    } finally {
      signal.removeEventListener('abort', abort);
    }
  }

  async #once(url: string, init: RequestInit, timeout: number, signal?: AbortSignal): Promise<Answer> {
    const limit = new AbortController();
    const cancel = this.#clock.timer(timeout, () => limit.abort());
    try {
      const response = await this.#fetch(url, {
        ...init,
        redirect: 'manual',
        signal: signal ? AbortSignal.any([signal, limit.signal]) : limit.signal,
      });
      return { status: response.status, headers: response.headers, text: await response.text() };
    } catch (cause) {
      if (cause instanceof FogError) throw cause;
      if (limit.signal.aborted) throw new FogTimeoutError(`No answer in ${timeout} ms.`, { cause });
      const code = (cause as { cause?: { code?: string } }).cause?.code;
      if (code === 'UND_ERR_CONNECT_TIMEOUT') throw new FogTimeoutError('The connection timed out.', { cause });
      throw new FogConnectionError(`The request did not get an answer${code ? ` (${code})` : ''}.`, { cause });
    } finally {
      cancel();
    }
  }

  [inspect.custom](): string {
    return `Transport { root: '${this.root}' }`;
  }
}
