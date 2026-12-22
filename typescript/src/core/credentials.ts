// MIT License
// Copyright (c) 2026 FOG Project

import { rules } from '../generated/rules.js';
import { apiError, FogApiError, FogAuthenticationError } from './errors.js';

// Node's inspect() asks an object for this. Set on the prototype, so the
// published types do not need Node's.
const inspected = (target: { prototype: object }, text: () => string): void => {
  Object.defineProperty(target.prototype, Symbol.for('nodejs.util.inspect.custom'), { value: text });
};

/** What the client hands a credential for one request. */
export interface TokenContext {
  /** A token the server just refused. Give another one. */
  rejected?: string;
  /** The token endpoint of this server. */
  tokenUrl: string;
  /**
   * One POST with the client's trust, timeout, user agent and retry rules. A
   * rejected client is not retried.
   */
  post(url: string, headers: Record<string, string>, body: string): Promise<{
    status: number;
    headers: Headers;
    text: string;
  }>;
  /** Milliseconds since the epoch. */
  now(): number;
}

export interface Credential {
  getToken(context: TokenContext): Promise<string>;
}

/** A fog_ API token, sent as it is. */
export class StaticToken implements Credential {
  readonly #token: string;

  constructor(token: string) {
    this.#token = token;
  }

  async getToken(_context?: TokenContext): Promise<string> {
    return this.#token;
  }
}
inspected(StaticToken, () => 'StaticToken { [hidden] }');

// application/x-www-form-urlencoded, as RFC 6749 section 2.3.1 asks.
const form = (value: string): string => new URLSearchParams({ v: value }).toString().slice(2);

interface Issued {
  token: string;
  refreshAt: number;
  expiresAt: number;
}

// The server refused this client. Asking again counts toward its lockout.
const refusedClient = (error: unknown): boolean =>
  error instanceof FogApiError &&
  ((rules.auth.rejectedClientErrors as readonly string[]).includes(error.code) ||
    (rules.retry.neverRetryCodes as readonly string[]).includes(error.code));

/** OAuth 2.0 client credentials. Refreshes before the token expires. */
export class ClientCredentials implements Credential {
  readonly #clientId: string;
  readonly #clientSecret: string;
  readonly #scope: string | undefined;
  readonly #issued = new Map<string, Issued>();
  readonly #pending = new Map<string, Promise<string>>();

  constructor(clientId: string, clientSecret: string, scope?: string) {
    this.#clientId = clientId;
    this.#clientSecret = clientSecret;
    this.#scope = scope;
  }

  getToken(context: TokenContext): Promise<string> {
    const { tokenUrl, rejected } = context;
    const issued = this.#issued.get(tokenUrl);
    if (issued && issued.token !== rejected && context.now() < issued.refreshAt) {
      return Promise.resolve(issued.token);
    }
    let pending = this.#pending.get(tokenUrl);
    if (!pending) {
      pending = this.#fetch(context).finally(() => this.#pending.delete(tokenUrl));
      this.#pending.set(tokenUrl, pending);
    }
    // A failed early refresh does not spoil a token that still works.
    return pending.catch((error: unknown) => {
      const held = this.#issued.get(tokenUrl);
      if (!held || held.token === rejected || context.now() >= held.expiresAt) throw error;
      if (refusedClient(error)) held.refreshAt = held.expiresAt;
      return held.token;
    });
  }

  async #fetch(context: TokenContext): Promise<string> {
    const basic = Buffer.from(`${form(this.#clientId)}:${form(this.#clientSecret)}`).toString('base64');
    const body = new URLSearchParams({ grant_type: 'client_credentials' });
    if (this.#scope !== undefined) body.set('scope', this.#scope);
    const asked = context.now();
    const answer = await context.post(
      context.tokenUrl,
      {
        authorization: `Basic ${basic}`,
        'content-type': 'application/x-www-form-urlencoded',
        accept: 'application/json',
      },
      body.toString());
    let json: Record<string, unknown> = {};
    try {
      json = (JSON.parse(answer.text) ?? {}) as Record<string, unknown>;
    } catch {
      // Handled below by the status.
    }
    if (answer.status !== 200) {
      if (typeof json.error !== 'string') {
        throw apiError(answer.status, answer.headers, answer.text, context.now());
      }
      throw new FogAuthenticationError({
        status: answer.status,
        code: json.error,
        title: json.error,
        detail: typeof json.error_description === 'string' ? json.error_description : '',
        errors: [],
        requestId: answer.headers.get('FOG-Request-Id') ?? undefined,
        retryAfter: undefined,
        headers: answer.headers,
        body: answer.text,
      });
    }
    const token = json.access_token;
    if (typeof token !== 'string' || !token) {
      // The body is not kept: it may hold a token under another name.
      throw new FogApiError({
        status: 200, code: '', title: 'The token answer has no access_token.', detail: '', errors: [],
        requestId: answer.headers.get('FOG-Request-Id') ?? undefined, retryAfter: undefined,
        headers: answer.headers, body: '',
      });
    }
    // Some servers write the number as a string.
    const given = json.expires_in;
    const lifetime = typeof given === 'number' || (typeof given === 'string' && /^\d+(\.\d+)?$/.test(given))
      ? Number(given)
      : Infinity;
    const early = Math.min(rules.auth.refreshEarlySeconds, lifetime * rules.auth.refreshEarlyFraction);
    this.#issued.set(context.tokenUrl, {
      token,
      refreshAt: asked + (lifetime - early) * 1000,
      expiresAt: asked + lifetime * 1000,
    });
    return token;
  }
}
inspected(ClientCredentials, () => 'ClientCredentials { [hidden] }');
