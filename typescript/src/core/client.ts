// MIT License
// Copyright (c) 2026 FOG Project

import { resourceTable, type Resources } from '../generated/resources.js';
import { StaticToken, type Credential } from './credentials.js';
import { FogError } from './errors.js';
import {
  buildResource, queryString, result, untypedEntry, type Result, type UntypedResource,
} from './resource.js';
import { Transport, type CallOptions, type PostOptions, type TransportOptions } from './transport.js';

export interface FogClientOptions extends Omit<TransportOptions, 'baseUrl' | 'credential'> {
  /** The FOG web root. Falls back to FOG_SDK_SERVER. */
  baseUrl?: string;
  /** Falls back to a StaticToken of FOG_SDK_TOKEN. */
  credential?: Credential;
}

export interface RequestOptions extends CallOptions, PostOptions {
  query?: Record<string, unknown>;
  body?: unknown;
  ifMatch?: string;
  ifNoneMatch?: string;
}

// The resources are added to every client from the generated table.
export interface FogClient extends Resources {}

export class FogClient {
  readonly #transport: Transport;

  constructor(options: FogClientOptions = {}) {
    const baseUrl = options.baseUrl ?? process.env.FOG_SDK_SERVER;
    const token = process.env.FOG_SDK_TOKEN;
    const credential = options.credential ?? (token ? new StaticToken(token) : undefined);
    if (!baseUrl) throw new FogError('No server: give baseUrl or set FOG_SDK_SERVER.');
    if (!credential) throw new FogError('No credential: give credential or set FOG_SDK_TOKEN.');
    this.#transport = new Transport({ ...options, baseUrl, credential });
    for (const [name, entry] of Object.entries(resourceTable)) {
      Object.defineProperty(this, name, { value: buildResource(this.#transport, entry), enumerable: true });
    }
  }

  /** Any v2 path, with the same credentials, retries and errors. */
  async request<T = unknown>(method: string, path: string, options: RequestOptions = {}): Promise<Result<T>> {
    const { query, ...rest } = options;
    return result<T>(await this.#transport.send(method, path, {
      ...rest,
      ...(query === undefined ? {} : { query: queryString(query) }),
    }));
  }

  /** A resource the package has no types for, such as '/ext/widgets'. */
  resource(path: string): UntypedResource {
    return buildResource(this.#transport, untypedEntry(path)) as UntypedResource;
  }

  toJSON(): { baseUrl: string } {
    return { baseUrl: this.#transport.root };
  }
}
// What Node's inspect() shows. Set here, so the published types need no Node.
Object.defineProperty(FogClient.prototype, Symbol.for('nodejs.util.inspect.custom'), {
  value(this: FogClient) {
    return `FogClient { baseUrl: '${this.toJSON().baseUrl}' }`;
  },
});
