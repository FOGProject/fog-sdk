// MIT License
// Copyright (c) 2026 FOG Project
//
// What every resource does, built from the generated table.

import { paging } from '../generated/rules.js';
import { apiError, FogApiError, FogError, FogPreconditionFailedError } from './errors.js';
import type { Answer, CallOptions, PostOptions, Transport } from './transport.js';

export type { CallOptions, PostOptions } from './transport.js';

export interface Result<T> {
  data: T;
  etag: string | undefined;
  requestId: string | undefined;
  status: number;
  headers: Headers;
  notModified?: false;
}

/** The answer of a get whose ifNoneMatch still holds. */
export interface NotModified extends Omit<Result<undefined>, 'notModified'> {
  notModified: true;
}

export interface ListPage<T> {
  data: T[];
  total: number;
  nextCursor: string | null;
  prevCursor: string | null;
  requestId: string | undefined;
  status: number;
  headers: Headers;
}

/** Iterates items. Pages are read when they are needed. */
export interface Pager<T> extends AsyncIterable<T> {
  byPage(): AsyncIterableIterator<ListPage<T>>;
}

export interface ListQuery<Filter, Field extends string, Sort extends string> {
  filter?: Filter;
  fields?: Field[];
  sort?: Sort[];
  limit?: number;
  cursor?: string;
}

export interface GetOptions<Field extends string> extends CallOptions {
  fields?: Field[];
}

export interface MatchOptions extends CallOptions {
  /** The etag of the version to change. */
  ifMatch?: string;
}

export interface ModifyOptions extends CallOptions {
  /** New tries after a 412. */
  preconditionRetries?: number;
}

export interface ListMethods<T, Filter, Field extends string, Sort extends string> {
  list(query?: ListQuery<Filter, Field, Sort>, options?: CallOptions): Pager<T>;
}

export interface GetMethods<T, Field extends string> {
  get(id: number, options: GetOptions<Field> & { ifNoneMatch: string }): Promise<Result<T> | NotModified>;
  get(id: number, options?: GetOptions<Field>): Promise<Result<T>>;
}

export interface CreateMethods<Body, T> {
  create(body: Body, options?: CallOptions & PostOptions): Promise<Result<T>>;
}

export interface ReplaceMethods<Body, T> {
  replace(id: number, body: Body, options?: MatchOptions): Promise<Result<T>>;
}

export interface PatchMethods<Body, T> {
  patch(id: number, body: Body, options?: MatchOptions): Promise<Result<T>>;
}

export interface ModifyMethods<Current, Body, T> {
  /** Gets, calls `change`, and patches what it returns with If-Match. */
  modify(id: number, change: (current: Current) => Body | Promise<Body>, options?: ModifyOptions): Promise<Result<T>>;
}

export interface DeleteMethods {
  delete(id: number, options?: MatchOptions): Promise<Result<void>>;
}

export type Item = Record<string, unknown>;

/** A resource the package has no types for, such as a plugin's. */
export interface UntypedResource extends
  ListMethods<Item, Item, string, string>,
  GetMethods<Item, string>,
  CreateMethods<Item, Item>,
  ReplaceMethods<Item, Item>,
  PatchMethods<Item, Item>,
  ModifyMethods<Item, Item, Item>,
  DeleteMethods {}

export interface OperationEntry {
  kind: 'list' | 'get' | 'create' | 'replace' | 'patch' | 'delete' | 'action' | 'read';
  method: string;
  path: string;
  id?: boolean;
  body?: boolean;
  multipart?: boolean;
}

export interface ResourceEntry {
  path: string;
  writable?: readonly string[];
  operations: Record<string, OperationEntry>;
}

export type ResourceTable = Record<string, ResourceEntry>;

export const untypedEntry = (path: string): ResourceEntry => ({
  path,
  operations: {
    list: { kind: 'list', method: 'GET', path: '' },
    get: { kind: 'get', method: 'GET', path: '/{id}', id: true },
    create: { kind: 'create', method: 'POST', path: '', body: true },
    replace: { kind: 'replace', method: 'PUT', path: '/{id}', id: true, body: true },
    patch: { kind: 'patch', method: 'PATCH', path: '/{id}', id: true, body: true },
    delete: { kind: 'delete', method: 'DELETE', path: '/{id}', id: true },
  },
});

/** Turns a plain object into query parameters: comma lists and filter[a][op]. */
export const queryString = (query: object): URLSearchParams => {
  const out = new URLSearchParams();
  const add = (name: string, value: unknown): void => {
    if (value === undefined) return;
    if (value === null) throw new FogError(`The query parameter ${name} is null.`);
    if (Array.isArray(value)) {
      if (value.length) out.append(name, value.join(','));
    } else if (typeof value === 'object') {
      for (const [key, inner] of Object.entries(value)) add(`${name}[${key}]`, inner);
    } else out.append(name, String(value));
  };
  for (const [name, value] of Object.entries(query)) add(name, value);
  return out;
};

export const result = <T>(answer: Answer): Result<T> => {
  let data: unknown;
  if (answer.text !== '') {
    try {
      data = JSON.parse(answer.text);
    } catch {
      throw apiError(answer.status, answer.headers, answer.text, 0);
    }
  }
  return {
    data: data as T,
    etag: answer.headers.get('ETag') ?? undefined,
    requestId: answer.headers.get('FOG-Request-Id') ?? undefined,
    status: answer.status,
    headers: answer.headers,
  };
};

const pager = <T>(transport: Transport, path: string, query: object, options: CallOptions): Pager<T> => {
  // Taken once, so every page sends the same filter, sort, fields and limit.
  const fixed = queryString(query);
  async function* byPage(): AsyncIterableIterator<ListPage<T>> {
    let cursor = fixed.get('cursor');
    do {
      const params = new URLSearchParams(fixed);
      if (cursor !== null) params.set('cursor', cursor);
      const answer = await transport.send('GET', path, { ...options, query: params });
      const { data: body, requestId, status, headers } = result<Record<string, unknown>>(answer);
      const items = body?.[paging.items];
      const page = body?.[paging.page] as Record<string, unknown> | undefined;
      if (!Array.isArray(items) || !page) {
        throw new FogApiError({
          status, code: '', title: 'The answer is not a page of a list.', detail: '', errors: [],
          requestId, retryAfter: undefined, headers, body: answer.text,
        });
      }
      cursor = (page[paging.nextCursor] as string | null | undefined) ?? null;
      yield {
        data: items as T[],
        total: page[paging.total] as number,
        nextCursor: cursor,
        prevCursor: (page[paging.prevCursor] as string | null | undefined) ?? null,
        requestId,
        status,
        headers,
      };
    } while (cursor !== null);
  }
  return {
    byPage,
    async *[Symbol.asyncIterator]() {
      for await (const page of byPage()) yield* page.data;
    },
  };
};

const at = (path: string, id: number | undefined): string => {
  if (id === undefined) return path;
  if (!Number.isSafeInteger(id) || id < 1) throw new FogError('An id is a whole number above 0.');
  return path.replace('{id}', String(id));
};

export const buildResource = (transport: Transport, entry: ResourceEntry): object => {
  const methods: Record<string, unknown> = {};
  for (const [name, op] of Object.entries(entry.operations)) {
    const path = (id?: number) => at(`${entry.path}${op.path}`, id);
    if (op.kind === 'list') {
      methods[name] = (query: object = {}, options: CallOptions = {}) =>
        pager(transport, path(), query, options);
    } else if (op.kind === 'get') {
      methods[name] = async (
        id: number,
        { fields, ifNoneMatch, ...options }: GetOptions<string> & { ifNoneMatch?: string } = {},
      ) => {
        const answer = await transport.send(op.method, path(id), {
          ...options,
          query: queryString({ fields }),
          ...(ifNoneMatch === undefined ? {} : { ifNoneMatch }),
        });
        const out = result(answer);
        return answer.status === 304 ? { ...out, data: undefined, notModified: true } : out;
      };
    } else {
      methods[name] = async (...args: unknown[]) => {
        const id = op.id ? (args.shift() as number) : undefined;
        const body = op.body ? args.shift() : undefined;
        const options = (args.shift() ?? {}) as MatchOptions & PostOptions;
        if (op.body && body === undefined) throw new FogError(`${name} needs a body.`);
        const sent = op.multipart ? { form: body as Record<string, unknown> } : { body };
        return result(await transport.send(op.method, path(id), { ...options, ...sent }));
      };
    }
  }

  const { get, patch } = methods as {
    get?: (id: number, options: CallOptions) => Promise<Result<Item>>;
    patch?: (id: number, body: unknown, options: MatchOptions) => Promise<Result<Item>>;
  };
  if (get && patch) {
    const { writable } = entry;
    methods.modify = async (
      id: number,
      change: (current: Item) => Item | Promise<Item>,
      { preconditionRetries = 0, ...options }: ModifyOptions = {},
    ) => {
      for (let attempt = 0; ; attempt += 1) {
        const current = await get(id, options);
        if (!current.etag) throw new FogError('The answer has no ETag, so the change cannot be guarded.');
        const changed = await change(current.data);
        const body = writable
          ? Object.fromEntries(Object.entries(changed).filter(([field]) => writable.includes(field)))
          : changed;
        try {
          return await patch(id, body, { ...options, ifMatch: current.etag });
        } catch (error) {
          if (!(error instanceof FogPreconditionFailedError) || attempt >= preconditionRetries) throw error;
        }
      }
    };
  }
  return methods;
};
