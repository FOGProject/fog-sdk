// MIT License
// Copyright (c) 2026 FOG Project
//
// The built-in fetch cannot take a CA or a connect timeout without undici's
// Agent. undici is an optional peer, loaded only when one of the two is set.

import * as tls from 'node:tls';
import { rules } from '../generated/rules.js';
import { checkTimeout } from './check.js';
import { FogError } from './errors.js';

export type Fetch = (url: string, init: RequestInit) => Promise<Response>;

export interface TrustOptions {
  /** PEM certificates to trust as well as the usual ones. */
  ca?: string | string[];
  /** Seconds to connect. The default is 10. */
  connectTimeout?: number;
}

/** The given CA certificates, added to the ones Node already trusts. */
export const trusted = (ca: string | string[]): string[] => {
  const current = (tls as { getCACertificates?: (type?: string) => string[] }).getCACertificates;
  return [...(current ? current('default') : tls.rootCertificates), ...[ca].flat()];
};

export const agentOptions = ({ ca, connectTimeout = rules.defaults.connectTimeoutSeconds }: TrustOptions) => ({
  connect: {
    ...(ca === undefined ? {} : { ca: trusted(ca) }),
    timeout: connectTimeout * 1000,
  },
});

export const createFetch = (options: TrustOptions): Fetch => {
  checkTimeout('connectTimeout', options.connectTimeout);
  if (options.ca === undefined && options.connectTimeout === undefined) {
    // Its own connect timeout is 10 s, which is the default here.
    return (url, init) => fetch(url, init);
  }
  let loaded: Promise<Fetch> | undefined;
  const load = async (): Promise<Fetch> => {
    let undici: typeof import('undici');
    try {
      undici = await import('undici');
    } catch (cause) {
      throw new FogError('Install the optional peer "undici" to use ca or connectTimeout.', { cause });
    }
    const dispatcher = new undici.Agent(agentOptions(options));
    return (url, init) =>
      undici.fetch(url, { ...(init as object), dispatcher }) as unknown as Promise<Response>;
  };
  return async (url, init) => {
    loaded ??= load();
    return (await loaded)(url, init);
  };
};
