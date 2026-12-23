// MIT License
// Copyright (c) 2026 FOG Project

import { rules } from '../generated/rules.js';
import { checkText, inspectAs } from './check.js';
import { FogApiError, tokenError } from './errors.js';
import { SECRETS } from './redact.js';

/** An answer from the token endpoint. */
export interface TokenAnswer {
  status: number;
  headers: Headers;
  text: string;
  /** The error of an answer that is not 200, with the secrets removed. */
  error?: FogApiError;
}

/** What the client hands a credential for one request. */
export interface TokenContext {
  /** A token the server just refused. Give another one. */
  readonly rejected?: string | undefined;
  /** The token endpoint of this server. */
  tokenUrl: string;
  /**
   * One POST with the client's trust, timeout, user agent and retry rules. A
   * rejected client is not retried.
   */
  post(url: string, headers: Record<string, string>, body: string): Promise<TokenAnswer>;
  /** @internal The same with one attempt and no wait, for an early refresh. */
  postOnce?(url: string, headers: Record<string, string>, body: string): Promise<TokenAnswer>;
  /** @internal Seconds since the epoch, from the client's clock. */
  now?(): number;
}

export interface Credential {
  getToken(context: TokenContext): Promise<string>;
}

/** A fog_ API token, sent as it is. */
export class StaticToken implements Credential {
  readonly #token: string;

  constructor(token: string) {
    checkText('token', token);
    this.#token = token;
  }

  async getToken(_context?: TokenContext): Promise<string> {
    return this.#token;
  }
}
inspectAs(StaticToken, () => 'StaticToken { [hidden] }');

// application/x-www-form-urlencoded, as RFC 6749 section 2.3.1 asks.
const form = (value: string): string => new URLSearchParams({ v: value }).toString().slice(2);

const clock = (context: TokenContext): number => context.now?.() ?? Date.now() / 1000;

interface Issued {
  token: string;
  refreshAt: number;
  expiresAt: number;
}

interface Pending {
  token: Promise<string>;
  early: boolean;
}

/** OAuth 2.0 client credentials. Refreshes before the token expires. */
export class ClientCredentials implements Credential {
  readonly #clientId: string;
  readonly #clientSecret: string;
  readonly #scope: string | undefined;
  readonly #issued = new Map<string, Issued>();
  readonly #pending = new Map<string, Pending>();
  readonly #refused = new Map<string, { error: unknown; until: number }>();

  constructor(clientId: string, clientSecret: string, scope?: string) {
    checkText('clientId', clientId);
    checkText('clientSecret', clientSecret);
    this.#clientId = clientId;
    this.#clientSecret = clientSecret;
    this.#scope = scope;
  }

  /** @internal What a server could echo back. */
  [SECRETS](): string[] {
    return [this.#clientSecret, this.#basic()];
  }

  getToken(context: TokenContext): Promise<string> {
    const { tokenUrl } = context;
    const held = this.#valid(context);
    if (held && clock(context) < held.refreshAt) return Promise.resolve(held.token);
    const refused = this.#refused.get(tokenUrl);
    if (refused && clock(context) < refused.until) {
      return held ? Promise.resolve(held.token) : Promise.reject(refused.error);
    }
    let pending = this.#pending.get(tokenUrl);
    // Another caller is refreshing early, and this one still has a token. Only
    // the caller that started the refresh waits for it (CR-4).
    if (pending && held) return Promise.resolve(held.token);
    if (!pending) {
      // Early: a token still works, so one quick attempt is enough.
      const early = held !== undefined;
      const token = this.#fetch(context, early).finally(() => this.#pending.delete(tokenUrl));
      pending = { token, early };
      this.#pending.set(tokenUrl, pending);
    }
    const { early } = pending;
    return pending.token.catch((error: unknown) => {
      const still = this.#valid(context);
      if (still) {
        still.refreshAt = clock(context) + rules.auth.refreshFailureSeconds;
        return still.token;
      }
      // This caller has no token at all, so the full retry rules apply to it.
      if (early) return this.getToken(context);
      throw error;
    });
  }

  // The held token, when it has not expired and was not refused.
  #valid(context: TokenContext): Issued | undefined {
    const issued = this.#issued.get(context.tokenUrl);
    return issued && issued.token !== context.rejected && clock(context) < issued.expiresAt ? issued : undefined;
  }

  #basic(): string {
    return Buffer.from(`${form(this.#clientId)}:${form(this.#clientSecret)}`).toString('base64');
  }

  async #fetch(context: TokenContext, early: boolean): Promise<string> {
    const body = new URLSearchParams({ grant_type: 'client_credentials' });
    if (this.#scope !== undefined) body.set('scope', this.#scope);
    const asked = clock(context);
    const post = (early && context.postOnce) || context.post;
    const answer = await post(
      context.tokenUrl,
      {
        authorization: `Basic ${this.#basic()}`,
        'content-type': 'application/x-www-form-urlencoded',
        accept: 'application/json',
      },
      body.toString());
    if (answer.status !== 200) {
      const error = answer.error ??
        tokenError(answer.status, answer.headers, answer.text, clock(context) * 1000, this[SECRETS]());
      // Asking again counts toward the server's lockout.
      if ((rules.auth.rejectedClientErrors as readonly string[]).includes(error.code)) {
        this.#refused.set(context.tokenUrl, { error, until: clock(context) + rules.auth.refreshFailureSeconds });
      }
      throw error;
    }
    let json: Record<string, unknown> = {};
    try {
      json = (JSON.parse(answer.text) ?? {}) as Record<string, unknown>;
    } catch {
      // No access_token, which is raised below.
    }
    const token = json.access_token;
    if (typeof token !== 'string' || !token) {
      // The body is not kept: it may hold a token under another name.
      throw new FogApiError({
        status: 200, code: '', title: 'The token answer has no access_token.', detail: '', errors: [],
        requestId: answer.headers.get('FOG-Request-Id') ?? undefined, retryAfter: undefined,
        headers: new Headers(), body: '',
      });
    }
    // Some servers write the number as a string.
    const given = json.expires_in;
    const lifetime = typeof given === 'number' || (typeof given === 'string' && /^\d+(\.\d+)?$/.test(given))
      ? Number(given)
      : Infinity;
    const margin = Math.min(rules.auth.refreshEarlySeconds, lifetime * rules.auth.refreshEarlyFraction);
    this.#refused.delete(context.tokenUrl);
    this.#issued.set(context.tokenUrl, { token, refreshAt: asked + lifetime - margin, expiresAt: asked + lifetime });
    return token;
  }
}
inspectAs(ClientCredentials, () => 'ClientCredentials { [hidden] }');
