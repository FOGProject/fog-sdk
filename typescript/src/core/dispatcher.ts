// MIT License
// Copyright (c) 2026 FOG Project
//
// The built-in fetch cannot take a CA or a connect timeout without undici's
// Agent. undici is an optional peer, loaded only when one of the two is set.

import * as tls from 'node:tls';
import { rules } from '../generated/rules.js';
import { checkTimeout } from './check.js';
import { FogError } from './errors.js';

/** `timeout` is the limit of the attempt, in seconds. */
export type Fetch = (url: string, init: RequestInit, timeout?: number) => Promise<Response>;

// The built-in fetch ends an answer after 300 s by itself, and takes no option
// for it. A longer timeout needs undici.
const BUILT_IN_SECONDS = 300;

export interface TrustOptions {
  /** PEM certificates to trust as well as the usual ones. */
  ca?: string | string[] | undefined;
  /** Seconds to connect. The default is 10. */
  connectTimeout?: number | undefined;
}

/** The given CA certificates, added to the ones Node already trusts. */
export const trusted = (ca: string | string[]): string[] => {
  const current = (tls as { getCACertificates?: (type?: string) => string[] }).getCACertificates;
  return [...(current ? current('default') : tls.rootCertificates), ...[ca].flat()];
};

export const agentOptions = ({ ca, connectTimeout = rules.defaults.connectTimeoutSeconds }: TrustOptions) => ({
  // No limit of its own on an answer: the timeout of the attempt is the limit.
  headersTimeout: 0,
  bodyTimeout: 0,
  connect: {
    ...(ca === undefined ? {} : { ca: trusted(ca) }),
    timeout: connectTimeout * 1000,
  },
});

export const createFetch = (options: TrustOptions): Fetch => {
  checkTimeout('connectTimeout', options.connectTimeout);
  // Its own connect timeout is 10 s, which is the default here.
  const builtIn = options.ca === undefined && options.connectTimeout === undefined;
  let loaded: Promise<Fetch> | undefined;
  const load = async (): Promise<Fetch> => {
    let undici: typeof import('undici');
    try {
      undici = await import('undici');
    } catch (cause) {
      throw new FogError(
        'Install the optional peer "undici" to use ca, connectTimeout or a timeout above 300 s.', { cause });
    }
    const dispatcher = new undici.Agent(agentOptions(options));
    return (url, init) =>
      undici.fetch(url, { ...(init as object), dispatcher }) as unknown as Promise<Response>;
  };
  return async (url, init, timeout = 0) => {
    if (builtIn && timeout <= BUILT_IN_SECONDS) return fetch(url, init);
    loaded ??= load();
    return (await loaded)(url, init);
  };
};
