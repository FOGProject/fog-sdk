// MIT License
// Copyright (c) 2026 FOG Project
//
// One request: credentials, retries, timeouts and errors.

import { randomUUID } from 'node:crypto';
import { posts, rules } from '../generated/rules.js';
import { checkCount, checkTimeout, inspectAs, jsonBody, plain } from './check.js';
import type { Credential, TokenAnswer, TokenContext } from './credentials.js';
import { createFetch, type Fetch, type TrustOptions } from './dispatcher.js';
import {
  apiError, FogApiError, FogConnectionError, FogError, FogTimeoutError, tokenError,
} from './errors.js';
import { redact, SECRETS, sentSecrets } from './redact.js';
import { userAgent } from './version.js';

/** @internal Test hook. Its times are in milliseconds, as timers are. */
export interface Clock {
  now(): number;
  sleep(ms: number, signal?: AbortSignal): Promise<void>;
  /** Calls `fire` after `ms`; the result cancels it. */
  timer(ms: number, fire: () => void): () => void;
}

/** @internal */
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
  /** Seconds for one attempt. The default is 60. */
  timeout?: number | undefined;
  /** Attempts after the first one. The default is 2. */
  maxRetries?: number | undefined;
  appId?: string | undefined;
  allowHttp?: boolean | undefined;
  /** @internal */
  clock?: Clock | undefined;
  /** @internal */
  random?: (() => number) | undefined;
}

/** Options every call takes. */
export interface CallOptions {
  /** Seconds for one attempt. */
  timeout?: number | undefined;
  /** Attempts after the first one. */
  maxRetries?: number | undefined;
  headers?: Record<string, string> | undefined;
  signal?: AbortSignal | undefined;
}

export interface PostOptions {
  /** A key of your own, or false to send none. A POST without one is never retried. */
  idempotencyKey?: string | false | undefined;
}

export interface SendOptions extends CallOptions, PostOptions {
  query?: URLSearchParams | undefined;
  /** Sent as JSON. */
  body?: unknown | undefined;
  /** Sent as multipart/form-data. */
  form?: Record<string, unknown> | undefined;
  ifMatch?: string | undefined;
  ifNoneMatch?: string | undefined;
  taskConfirmation?: string | undefined;
}

export interface Answer {
  status: number;
  headers: Headers;
  text: string;
  /** The fields of the data that hold a secret. */
  secrets?: readonly string[];
  /** The error for this answer, when it is not what the caller can use. */
  fail(title?: string, body?: string): FogApiError;
}

interface Received extends Omit<Answer, 'fail' | 'secrets'> {
  /** The body did not match its Content-Encoding. */
  undecodable?: boolean;
  /** The body of an error answer did not arrive in full. */
  cut?: boolean;
}

// A redirect is never followed: the token would go with it.
const isRedirect = (status: number): boolean => status >= 300 && status < 400 && status !== 304;

// The codes of zlib, brotli and zstd. A connection that ends early has none.
const undecodable = (error: unknown): boolean =>
  /^(Z_|ERR__|ERR_BROTLI|ZSTD_)/.test(String((error as { cause?: { code?: unknown } }).cause?.code));

// A new cause for an error. The transport's own object can keep the bytes of the
// request or of the answer, and so a credential (CL-11). `unknown` says that the
// answer can hold a secret the client does not know.
const safeCause = (error: unknown, secrets: readonly string[], unknown: boolean): Error => {
  const inner = ((error as { cause?: unknown }).cause ?? error) as { name?: unknown; code?: unknown; message?: unknown };
  const name = typeof inner.name === 'string' ? inner.name : 'Error';
  const parser = name === 'HTTPParserError';
  const made = new Error(unknown && parser ? '[redacted]' : redact(String(inner.message ?? ''), secrets));
  made.name = name;
  return typeof inner.code === 'string' ? Object.assign(made, { code: redact(inner.code, secrets) }) : made;
};

// A path of the document, `{id}` and all, as a pattern.
const template = (path: string): RegExp => new RegExp(`^${path.replaceAll('{id}', '[0-9]+')}/?$`);
const keylessPosts = posts.keyless.map(template);
const secretPosts = Object.entries(posts.secrets).map(([path, fields]) => [template(path), fields] as const);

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

// The data of a {name, data} pair.
const fileContent = (data: unknown): Blob => {
  if (data instanceof Blob) return data;
  if (typeof data === 'string' || data instanceof ArrayBuffer || ArrayBuffer.isView(data)) {
    return new Blob([data as BlobPart]);
  }
  throw new FogError('The data of a file is a string, bytes or a Blob.');
};

const multipart = async (
  fields: Record<string, unknown>,
): Promise<{ bytes: Uint8Array<ArrayBuffer>; type: string }> => {
  if (!plain(fields)) throw new FogError('An upload takes an object of field names and values.');
  const form = new FormData();
  for (const [name, value] of Object.entries(fields)) {
    for (const part of [value].flat()) {
      if (part instanceof Blob) form.append(name, part);
      else if (typeof part === 'object' && part !== null && ('data' in part || 'name' in part)) {
        const file = part as { name: unknown; data: unknown };
        if (typeof file.name !== 'string' || !file.name) throw new FogError(`A file of "${name}" has no name.`);
        form.append(name, fileContent(file.data), file.name);
      } else if (typeof part === 'string' || typeof part === 'boolean' || Number.isFinite(part)) {
        form.append(name, String(part));
      } else if (part !== undefined) {
        throw new FogError(`The upload field "${name}" takes a file, {name, data}, a string, a number or a boolean.`);
      }
    }
  }
  // Serialized once, so every attempt sends the same boundary and bytes.
  const response = new Response(form);
  return {
    bytes: new Uint8Array(await response.arrayBuffer()),
    type: response.headers.get('content-type') ?? 'multipart/form-data',
  };
};

// A credential's error can be shared by many calls, and each has its own key.
const copied = (error: FogError): FogError => {
  const own = Object.getOwnPropertyDescriptors(error) as PropertyDescriptorMap;
  own.stack = { value: error.stack, writable: true, configurable: true };
  return Object.create(Object.getPrototypeOf(error), own) as FogError;
};

// The error of a POST, with the key that was sent, so a caller can resume.
const keyed = (error: unknown, key: string, signal?: AbortSignal): unknown => {
  if (signal?.aborted && error === signal.reason) {
    // One signal can cancel many calls, so each gets an error of its own.
    const reason = error as { message?: string; name?: string } | undefined;
    const canceled = new DOMException(reason?.message ?? 'The call was canceled.', reason?.name ?? 'AbortError');
    return Object.assign(canceled, { cause: error, idempotencyKey: key });
  }
  if (error instanceof FogError) error.idempotencyKey = key;
  return error;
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
  // The token the server last refused, until the credential gives another.
  #refusedToken: string | undefined;
  #lastToken: string | undefined;

  constructor(options: TransportOptions) {
    let url: URL;
    try {
      url = new URL(options.baseUrl);
    } catch {
      throw new FogError('baseUrl is not a URL.');
    }
    // The text is checked: a lone "?" or "#" parses to an empty query.
    if (url.username || url.password || /[?#]/.test(String(options.baseUrl))) {
      throw new FogError('baseUrl must not hold a user, a password, a query or a fragment.');
    }
    if (url.protocol !== 'https:' && !(url.protocol === 'http:' && options.allowHttp)) {
      throw new FogError('baseUrl must be https. Set allowHttp to use plain HTTP.');
    }
    checkTimeout('timeout', options.timeout);
    checkCount('maxRetries', options.maxRetries);
    this.root = url.href.replace(/\/+$/, '');
    this.timeout = options.timeout ?? rules.defaults.timeoutSeconds;
    this.maxRetries = options.maxRetries ?? rules.retry.maxRetries;
    this.userAgent = userAgent(options.appId);
    this.#credential = options.credential;
    this.#fetch = createFetch(options);
    this.#clock = options.clock ?? systemClock;
    this.#random = options.random ?? Math.random;
  }

  // The URL a path gives, only if it stays under /api/v2/.
  #target(path: string): string {
    // A server may decode %2f, %5c and %00 into a separator or an end.
    if (!path.startsWith('/') || path.startsWith('//') || /[\u0000-\u001f\u007f\\?#]|%(2f|5c|00)/i.test(path)) {
      throw new FogError('A path starts with one "/" and holds no control character, backslash, query, ' +
        'fragment, %2f, %5c or %00.');
    }
    const target = new URL(`${this.root}/api/v2${path}`);
    if (!target.href.startsWith(`${this.root}/api/v2/`)) {
      throw new FogError('The path leaves /api/v2/.');
    }
    return target.href;
  }

  // The key of a POST: the option, else the header, else a new one.
  #idempotencyKey(given: unknown): string {
    if (given === undefined) return randomUUID();
    const longest = rules.maxIdempotencyKeyLength;
    if (typeof given !== 'string' || given.length > longest || !/^[!-~]([ -~]*[!-~])?$/.test(given)) {
      throw new FogError(`An idempotency key is 1 to ${longest} printable ASCII characters, with no space at either end.`);
    }
    return given;
  }

  async send(method: string, path: string, options: SendOptions = {}): Promise<Answer> {
    if (typeof method !== 'string' || !/^[!#$%&'*+.^_`|~0-9A-Za-z-]+$/.test(method)) {
      throw new FogError('The method is not an HTTP token.');
    }
    checkTimeout('timeout', options.timeout);
    checkCount('maxRetries', options.maxRetries);
    const target = this.#target(path);
    const verb = method.toUpperCase();
    if ((verb === 'GET' || verb === 'HEAD') && (options.body !== undefined || options.form !== undefined)) {
      throw new FogError(`A ${verb} cannot have a body.`);
    }
    const query = options.query?.toString();
    const url = `${target}${query ? `?${query}` : ''}`;
    const entries: Array<[string, string]> = [['accept', 'application/json'], ['user-agent', this.userAgent]];

    let body: string | Uint8Array<ArrayBuffer> | undefined;
    if (options.form !== undefined) {
      const form = await multipart(options.form);
      body = form.bytes;
      entries.push(['content-type', form.type]);
    } else if (options.body !== undefined) {
      body = jsonBody(options.body);
      entries.push(['content-type', 'application/json']);
    }
    const headers = Object.entries(options.headers ?? {});
    const isKey = ([name]: [string, string]) => verb === 'POST' && name.toLowerCase() === 'idempotency-key';
    // As the caller wrote it: Headers would trim it.
    const keyHeader = headers.filter(isKey).at(-1)?.[1];
    entries.push(...headers.filter((entry) => !isKey(entry)));
    // After the caller's headers, so the option wins.
    if (options.ifMatch !== undefined) entries.push(['if-match', options.ifMatch]);
    if (options.ifNoneMatch !== undefined) entries.push(['if-none-match', options.ifNoneMatch]);
    if (options.taskConfirmation !== undefined) entries.push(['fog-task-confirmation', options.taskConfirmation]);
    // Headers would send null as the text "null". Undefined is not given (DT-3).
    const conditional = ([name]: [string, unknown]) => /^(if-(none-)?match|fog-task-confirmation)$/i.test(name);
    const refused = entries.find((entry) => conditional(entry) && (entry[1] as unknown) === null);
    const give = (name: string) => (/^if-/i.test(name) ? 'an ETag' : 'its value');
    if (refused) throw new FogError(`${refused[0]} is null. Give ${give(refused[0])}, or leave it out.`);
    const base = headerSet(entries.filter((entry) => !conditional(entry) || (entry[1] as unknown) !== undefined));
    // The server reads a blank If-Match or If-None-Match as none, so the write would have no guard. It answers a
    // blank FOG-Task-Confirmation with 409 task.confirmation_changed, and that is no confirmation either (DT-3).
    for (const name of ['If-Match', 'If-None-Match', 'FOG-Task-Confirmation']) {
      if (base.get(name)?.trim() === '') throw new FogError(`${name} is empty. Give ${give(name)}, or leave it out.`);
    }
    // The path under /api/v2 that is sent, with its dots resolved and its escapes
    // decoded, as the server reads it.
    const sent = target.slice(`${this.root}/api/v2`.length)
      .replace(/%([0-9a-fA-F]{2})/g, (_, hex: string) => String.fromCharCode(parseInt(hex, 16)));
    const keyless = verb === 'POST' && keylessPosts.some((pattern) => pattern.test(sent));
    const secrets = verb === 'POST' ? secretPosts.find(([pattern]) => pattern.test(sent))?.[1] : undefined;
    let key: string | undefined;
    if (keyless) {
      if (keyHeader !== undefined || (options.idempotencyKey !== undefined && options.idempotencyKey !== false)) {
        throw new FogError(`POST ${sent} takes no Idempotency-Key, and the server refuses one. Give none.`);
      }
    } else if (verb === 'POST' && options.idempotencyKey !== false) {
      base.set('idempotency-key', this.#idempotencyKey(
        options.idempotencyKey !== undefined ? options.idempotencyKey : keyHeader));
      key = base.get('idempotency-key')!;
    }

    try {
      // The answer to such a POST can hold a secret that is new.
      const answer = await this.#attempts(verb, url, base, body, key, keyless, secrets !== undefined, options);
      return secrets ? { ...answer, secrets } : answer;
    } catch (error) {
      throw key === undefined ? error : keyed(error, key, options.signal);
    }
  }

  async #attempts(
    verb: string,
    url: string,
    base: Headers,
    body: string | Uint8Array<ArrayBuffer> | undefined,
    key: string | undefined,
    keyless: boolean,
    unknown: boolean,
    options: SendOptions,
  ): Promise<Answer> {
    const repeatable = verb !== 'POST' || key !== undefined;
    const retries = options.maxRetries ?? this.maxRetries;
    const { signal } = options;

    let replayed = false;
    let refused: { token: string; error: FogApiError } | undefined;
    // Whether an earlier attempt may have done its work unseen.
    let lost = false;
    for (let attempt = 0; ;) {
      signal?.throwIfAborted();
      // A failure here is the credential's own and is not retried here.
      let token: string;
      const rejected = this.#refusedToken;
      try {
        token = await this.#token(signal);
      } catch (error) {
        throw key !== undefined && error instanceof FogError ? copied(error) : error;
      }
      this.#lastToken = token;
      if (rejected !== undefined && token !== rejected && this.#refusedToken === rejected) {
        this.#refusedToken = undefined;
      }
      if (refused && token === refused.token) throw refused.error;
      refused = undefined;
      if (typeof token !== 'string' || !/^[\x21-\x7e]+$/.test(token)) {
        throw new FogError('The credential gave a token that cannot go in a header.');
      }
      const headers = new Headers(base);
      headers.set('authorization', `Bearer ${token}`);

      let received: Received;
      try {
        const known = [token, `Bearer ${token}`, ...this.#secrets()];
        received = await this.#once(
          url, { method: verb, headers, ...(body === undefined ? {} : { body }) }, options.timeout ?? this.timeout, { known, unknown }, signal);
      } catch (error) {
        signal?.throwIfAborted();
        if (!(error instanceof FogConnectionError) || !repeatable || attempt >= retries) throw error;
        lost = true;
        await this.#clock.sleep(this.#backoff(attempt++), signal);
        continue;
      }
      this.#refuseRedirect(received.status);
      const { status } = received;
      const failure = (title?: string, body = received.text): FogApiError => {
        const secrets = [token, ...this.#secrets()];
        const error = apiError(status, received.headers, body, this.#clock.now(), secrets, received.cut);
        if (title !== undefined) error.message = `${status}: ${title}`;
        if (key !== undefined) error.idempotencyKey = key;
        if (lost) error.answerLost = true;
        return error;
      };
      if ((status >= 200 && status < 300) || status === 304) {
        if (received.undecodable && status !== 304) throw failure('The body of the answer cannot be decoded.', '');
        return { ...received, fail: failure };
      }
      const error = failure();
      // An earlier attempt deleted it, and its answer was lost. A 404 that is
      // not about the object, such as a proxy's, still raises.
      const { goneCodeSuffix, notGoneCodes } = rules.delete;
      if (verb === 'DELETE' && status === 404 && lost && error.code.endsWith(goneCodeSuffix) &&
        !(notGoneCodes as readonly string[]).includes(error.code)) {
        return { ...received, text: '', fail: failure };
      }

      if (status === 401 && (rules.auth.refreshCodes as readonly string[]).includes(error.code)) {
        // Remembered even when this call cannot be sent again. A late answer
        // about an older token says nothing about the last one.
        if (token === this.#lastToken) this.#refusedToken = token;
        if (!replayed && repeatable) {
          replayed = true;
          refused = { token, error };
          continue;
        }
      }
      const wait = this.#wait(error, attempt);
      if (wait === undefined || !(repeatable || (keyless && this.#didNoWork(error))) || attempt >= retries) throw error;
      attempt += 1;
      await this.#clock.sleep(wait, signal);
    }
  }

  // Whether a POST that takes no key can be sent again: the answer says that the
  // server did nothing.
  #didNoWork(error: FogApiError): boolean {
    const { statuses, statusesWithRetryAfter } = rules.retry.keyless;
    return (statuses as readonly number[]).includes(error.status) ||
      ((statusesWithRetryAfter as readonly number[]).includes(error.status) && error.retryAfter !== undefined);
  }

  // Milliseconds to wait before a retry, or nothing when there must be none.
  #wait(error: FogApiError, attempt: number): number | undefined {
    const { neverRetryCodes, statuses, retryCodes, maxRetryAfterSeconds } = rules.retry;
    if ((neverRetryCodes as readonly string[]).includes(error.code)) return undefined;
    const retried = (statuses as readonly number[]).includes(error.status) ||
      retryCodes.some((rule) => rule.status === error.status && rule.code === error.code);
    if (!retried) return undefined;
    if (error.retryAfter === undefined) return this.#backoff(attempt);
    return error.retryAfter > maxRetryAfterSeconds ? undefined : error.retryAfter * 1000;
  }

  #backoff(attempt: number): number {
    const { baseDelaySeconds, maxDelaySeconds, jitter } = rules.retry;
    return Math.min(baseDelaySeconds * 2 ** attempt, maxDelaySeconds) * (1 - jitter * this.#random()) * 1000;
  }

  #refuseRedirect(status: number): void {
    if (isRedirect(status)) {
      throw new FogConnectionError(
        `The server answered ${status}, a redirect. It is not followed: the token would go with it.`);
    }
  }

  // What a server could echo, besides the token.
  #secrets(): string[] {
    return (this.#credential as { [SECRETS]?(): string[] })[SECRETS]?.() ?? [];
  }

  async #token(signal?: AbortSignal): Promise<string> {
    const refused = () => this.#refusedToken;
    const context: TokenContext = {
      // Read when it is used: the token can be refused while a credential waits.
      get rejected() { return refused(); },
      tokenUrl: `${this.root}/api/v1/oauth/token`,
      now: () => this.#clock.now() / 1000,
      post: (url, headers, body) => this.#tokenPost(url, headers, body, this.maxRetries),
      postOnce: (url, headers, body) => this.#tokenPost(url, headers, body, 0),
    };
    // Every failure is a FogError, so a failed POST can always carry its key.
    const token = (async () => this.#credential.getToken(context))().catch((error: unknown) => {
      if (error instanceof FogError) throw error;
      throw new FogError('The credential failed.', { cause: error });
    });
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

  // The token request is safe to repeat. Other calls can share it, so no
  // caller's signal cancels it.
  async #tokenPost(
    url: string,
    headers: Record<string, string>,
    body: string,
    retries: number,
  ): Promise<TokenAnswer> {
    const sent = headerSet([['user-agent', this.userAgent], ...Object.entries(headers)]);
    // What this request sends, and what the credential declares.
    const secrets = [...this.#secrets(), ...sentSecrets(sent, body)];
    for (let attempt = 0; ; attempt += 1) {
      let received: Received;
      try {
        // A token answer can hold a token that is new, however it breaks.
        received = await this.#once(
          url, { method: 'POST', headers: sent, body }, this.timeout, { known: secrets, unknown: true });
      } catch (error) {
        if (!(error instanceof FogConnectionError) || attempt >= retries) throw error;
        await this.#clock.sleep(this.#backoff(attempt));
        continue;
      }
      this.#refuseRedirect(received.status);
      if (received.status === 200) return received;
      const error = tokenError(
        received.status, received.headers, received.text, this.#clock.now(), secrets, received.cut);
      const refused = (rules.auth.rejectedClientErrors as readonly string[]).includes(error.code);
      const wait = refused || attempt >= retries ? undefined : this.#wait(error, attempt);
      if (wait === undefined) return { status: received.status, headers: error.headers, text: error.body, error };
      await this.#clock.sleep(wait);
    }
  }

  async #once(
    url: string,
    init: RequestInit,
    timeout: number,
    secrets: { known: readonly string[]; unknown: boolean },
    signal?: AbortSignal,
  ): Promise<Received> {
    const limit = new AbortController();
    const cancel = this.#clock.timer(timeout * 1000, () => limit.abort());
    try {
      const response = await this.#fetch(url, {
        ...init,
        redirect: 'manual',
        signal: signal ? AbortSignal.any([signal, limit.signal]) : limit.signal,
      }, timeout);
      const { status, headers } = response;
      // A redirect is refused, so its body is not waited for (ER-7).
      if (isRedirect(status)) {
        response.body?.cancel().catch(() => {});
        return { status, headers, text: '' };
      }
      // Read in parts, so what arrived of a cut body is kept.
      const parts: Uint8Array[] = [];
      const text = () => new TextDecoder().decode(Buffer.concat(parts));
      try {
        for await (const part of response.body ?? []) parts.push(part);
        return { status, headers, text: text() };
      } catch (error) {
        // The status arrived. A body that cannot be decoded does not undo it.
        if (!limit.signal.aborted && undecodable(error)) return { status, headers, text: '', undecodable: true };
        // Nor does one that is cut off, or too slow, undo the status of an error (ER-7).
        if (status >= 400 && !signal?.aborted) return { status, headers, text: text(), cut: true };
        throw error;
      }
    } catch (error) {
      if (error instanceof FogError) throw error;
      const cause = safeCause(error, secrets.known, secrets.unknown);
      if (limit.signal.aborted) throw new FogTimeoutError(`No answer in ${timeout} s.`, { cause });
      const code = (cause as { code?: string }).code;
      if (code === 'UND_ERR_CONNECT_TIMEOUT') throw new FogTimeoutError('The connection timed out.', { cause });
      if (code === 'UND_ERR_HEADERS_TIMEOUT' || code === 'UND_ERR_BODY_TIMEOUT') {
        throw new FogTimeoutError(`The server took too long to answer (${code}).`, { cause });
      }
      throw new FogConnectionError(`The request did not get an answer${code ? ` (${code})` : ''}.`, { cause });
    } finally {
      cancel();
    }
  }
}
inspectAs<Transport>(Transport, (transport) => `Transport { root: '${transport.root}' }`);
