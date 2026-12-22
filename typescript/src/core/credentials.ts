// MIT License
// Copyright (c) 2026 FOG Project

import { inspect } from 'node:util';
import { apiError, FogApiError, FogAuthenticationError } from './errors.js';

/** What the client hands a credential for one request. */
export interface TokenContext {
  /** A token the server just refused. Give another one. */
  rejected?: string;
  /** The token endpoint of this server. */
  tokenUrl: string;
  /** One POST with the client's trust, timeout and user agent. Never retried. */
  post(url: string, headers: Record<string, string>, body: string): Promise<{
    status: number;
    headers: Headers;
    text: string;
  }>;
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

  [inspect.custom](): string {
    return 'StaticToken { [hidden] }';
  }
}

// application/x-www-form-urlencoded, as RFC 6749 section 2.3.1 asks.
const form = (value: string): string => new URLSearchParams({ v: value }).toString().slice(2);

interface Issued {
  token: string;
  refreshAt: number;
}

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
    return pending;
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
    const lifetime = typeof json.expires_in === 'number' ? json.expires_in : Infinity;
    const early = Math.min(300, lifetime / 2);
    this.#issued.set(context.tokenUrl, { token, refreshAt: asked + (lifetime - early) * 1000 });
    return token;
  }

  [inspect.custom](): string {
    return 'ClientCredentials { [hidden] }';
  }
}
