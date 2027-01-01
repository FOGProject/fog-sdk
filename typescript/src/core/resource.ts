// MIT License
// Copyright (c) 2026 FOG Project
//
// What every resource does, built from the generated table.

import { isDeepStrictEqual } from 'node:util';
import { paging } from '../generated/rules.js';
import { checkCount, jsonBody, plain } from './check.js';
import { FogError, FogPreconditionFailedError } from './errors.js';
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
  /** The other fields of the answer, such as `serverId` of a remote export. A page of the client always has it. */
  extra?: Record<string, unknown> | undefined;
}

/** Iterates items. Pages are read when they are needed. */
export interface Pager<T> extends AsyncIterable<T> {
  byPage(): AsyncIterableIterator<ListPage<T>>;
}

/** An object asked for with `fields`: the id, or what `Kept` names, and whatever was named. */
export type Narrowed<T, Kept extends keyof T = Extract<keyof T, 'id'>> = Partial<T> & Pick<T, Kept>;

export interface ListQuery<Filter, Field extends string, Sort extends string> {
  filter?: Filter | undefined;
  fields?: Field[] | undefined;
  sort?: Sort[] | undefined;
  limit?: number | undefined;
  cursor?: string | undefined;
}

export interface GetOptions<Field extends string> extends CallOptions {
  fields?: Field[] | undefined;
}

export interface MatchOptions extends CallOptions {
  /** The etag of the version to change. */
  ifMatch?: string | undefined;
}

export interface ConfirmOptions extends CallOptions {
  /** The `conflicts[].actions.cancelConfirmation` of the task conflict that was reviewed. */
  taskConfirmation?: string | undefined;
}

export interface ModifyOptions extends CallOptions {
  /** How many times `change` is called again after a 412. The default is 0. */
  preconditionRetries?: number | undefined;
}

export interface ListMethods<
  T, Filter, Field extends string, Sort extends string, Kept extends keyof T = Extract<keyof T, 'id'>,
> {
  list(query?: ListQuery<Filter, Field, Sort> & { fields?: undefined }, options?: CallOptions): Pager<T>;
  list(query: ListQuery<Filter, Field, Sort>, options?: CallOptions): Pager<Narrowed<T, Kept>>;
}

/** The list of what belongs to one object: `id` is the one of that object. */
export interface ListOfOneMethods<
  T, Filter, Field extends string, Sort extends string, Kept extends keyof T = Extract<keyof T, 'id'>,
> {
  list(id: number, query?: ListQuery<Filter, Field, Sort> & { fields?: undefined }, options?: CallOptions): Pager<T>;
  list(id: number, query: ListQuery<Filter, Field, Sort>, options?: CallOptions): Pager<Narrowed<T, Kept>>;
}

export interface GetMethods<T, Field extends string, Kept extends keyof T = Extract<keyof T, 'id'>> {
  get(id: number, options: GetOptions<Field> & { fields?: undefined; ifNoneMatch: string }):
    Promise<Result<T> | NotModified>;
  get(id: number, options?: GetOptions<Field> & { fields?: undefined; ifNoneMatch?: undefined }): Promise<Result<T>>;
  get(id: number, options: GetOptions<Field> & { ifNoneMatch: string }):
    Promise<Result<Narrowed<T, Kept>> | NotModified>;
  get(id: number, options?: GetOptions<Field> & { ifNoneMatch?: undefined }): Promise<Result<Narrowed<T, Kept>>>;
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
  /**
   * Gets, calls `change`, and patches what it returns with If-Match. `change`
   * returns only the fields to change; {} sends nothing.
   */
  modify(id: number, change: (current: Current) => Body | Promise<Body>, options?: ModifyOptions): Promise<Result<T>>;
}

export interface DeleteMethods {
  delete(id: number, options?: MatchOptions): Promise<Result<void>>;
}

/** A delete of a kind that has no version to compare. */
export interface PlainDeleteMethods {
  delete(id: number, options?: CallOptions): Promise<Result<void>>;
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
  pathParameters?: readonly string[];
  /** `option`: the body is not required, and the options hold it. */
  body?: boolean | 'option';
  multipart?: boolean;
}

export interface ResourceEntry {
  path: string;
  writable?: readonly string[];
  /** Fields the server masks or never answers. */
  masked?: readonly string[];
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


const unsendable = (name: string): FogError =>
  new FogError(`The query parameter ${name} holds a value that cannot be sent.`);

const scalar = (name: string, value: unknown): string => {
  if (typeof value === 'string' || typeof value === 'boolean' || Number.isFinite(value)) return String(value);
  throw unsendable(name);
};

/**
 * Turns a plain object into query parameters: comma lists and filter[a][op].
 * A value that cannot be sent raises. A dropped filter would match more rows.
 */
export const queryString = (query: object): URLSearchParams => {
  if (!plain(query)) throw unsendable('query');
  const out = new URLSearchParams();
  const nested = (name: string, value: Record<string, unknown>) => {
    const entries = Object.entries(value);
    if (!entries.length || entries.some(([key]) => /[[\]]/.test(key))) throw unsendable(name);
    for (const [key, inner] of entries) out.append(`${name}[${key}]`, scalar(`${name}[${key}]`, inner));
  };
  for (const [name, value] of Object.entries(query)) {
    // A filter written as one key, filter[name], is a filter too.
    if (name.startsWith('filter[')) {
      if (!/^filter(\[[^[\]]+\]){1,2}$/.test(name)) throw unsendable(name);
      out.append(name, scalar(name, value));
      continue;
    }
    if (value === undefined) continue;
    if (name === 'filter') {
      if (!plain(value)) throw unsendable(name);
      for (const [field, test] of Object.entries(value)) {
        const key = `filter[${field}]`;
        if (/[[\]]/.test(field)) throw unsendable(key);
        if (plain(test)) nested(key, test);
        else out.append(key, scalar(key, test));
      }
    } else if (Array.isArray(value)) {
      if (value.length) out.append(name, value.map((entry) => scalar(name, entry)).join(','));
    } else if (plain(value)) nested(name, value);
    else out.append(name, scalar(name, value));
  }
  return out;
};

// console.dir() and console.table() skip the inspect hook, so a secret field is
// not enumerable. data.secret and JSON.stringify() still give it. A spread copy
// and structuredClone() do not.
const hide = (data: Record<string, unknown>, fields: readonly string[]): void => {
  const held = fields.filter((name) => Object.hasOwn(data, name));
  for (const name of held) Object.defineProperty(data, name, { enumerable: false });
  Object.defineProperties(data, {
    toJSON: { value: () => ({ ...data, ...Object.fromEntries(held.map((name) => [name, data[name]])) }) },
    [Symbol.for('nodejs.util.inspect.custom')]: {
      value: () => ({ ...data, ...Object.fromEntries(held.map((name) => [name, '[redacted]'])) }),
    },
  });
};

// The tag of the body comes first: a web server that compresses the answer
// changes the header. A header is used as it is, W/ and all (DT-2).
const tagOf = (data: unknown, headers: Headers): string | undefined => {
  const tag = plain(data) ? data.etag : undefined;
  return typeof tag === 'string' && tag !== '' ? tag : headers.get('ETag') ?? undefined;
};

export const result = <T>(answer: Answer): Result<T> => {
  let data: unknown;
  if (answer.text !== '') {
    try {
      data = JSON.parse(answer.text);
    } catch {
      // The broken text of an answer with a secret is not kept.
      throw answer.fail('The answer is not JSON.', answer.secrets ? '' : undefined);
    }
  }
  if (answer.secrets && plain(data)) hide(data, answer.secrets);
  return {
    data: data as T,
    etag: tagOf(data, answer.headers),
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
    const seen = new Set<string>();
    do {
      if (cursor !== null) seen.add(cursor);
      const params = new URLSearchParams(fixed);
      if (cursor !== null) params.set('cursor', cursor);
      const answer = await transport.send('GET', path, { ...options, query: params });
      const { data: body, requestId, status, headers } = result<Record<string, unknown>>(answer);
      const items = body?.[paging.items];
      const page = body?.[paging.page] as Record<string, unknown> | undefined;
      // A page that does not say whether there is another one would end the list early.
      if (!Array.isArray(items) || page?.[paging.nextCursor] === undefined) {
        throw answer.fail('The answer is not a page of a list.');
      }
      cursor = page[paging.nextCursor] as string | null;
      yield {
        data: items as T[],
        total: page[paging.total] as number,
        nextCursor: cursor,
        prevCursor: (page[paging.prevCursor] as string | null | undefined) ?? null,
        requestId,
        status,
        headers,
        extra: Object.fromEntries(
          Object.entries(body).filter(([name]) => name !== paging.items && name !== paging.page)),
      };
      if (cursor !== null && seen.has(cursor)) throw new FogError('The server repeated a cursor: the list cannot end.');
    } while (cursor !== null);
  }
  return {
    byPage,
    async *[Symbol.asyncIterator]() {
      for await (const page of byPage()) yield* page.data;
    },
  };
};

const pathId = (id: unknown): string => {
  if (!Number.isSafeInteger(id) || (id as number) < 1) throw new FogError('An id is a whole number above 0.');
  return String(id);
};

type Get = (id: number, options: CallOptions) => Promise<Result<Item>>;
type Patch = (id: number, body: unknown, options: MatchOptions) => Promise<Result<Item>>;

const modifier = (get: Get, patch: Patch, { writable, masked = [] }: ResourceEntry) =>
  async (
    id: number,
    change: (current: Item) => Item | Promise<Item>,
    { preconditionRetries = 0, ...options }: ModifyOptions = {},
  ): Promise<Result<Item>> => {
    checkCount('preconditionRetries', preconditionRetries);
    if (Object.keys(options.headers ?? {}).some((name) => /^if-(none-)?match$/i.test(name))) {
      throw new FogError('modify() sets the conditional headers itself. Leave out If-Match and If-None-Match.');
    }
    let current = await get(id, options);
    for (let attempt = 0; ; attempt += 1) {
      const changed = await change(structuredClone(current.data));
      if (!plain(changed)) throw new FogError('change must return an object of the fields to change.');
      // Through JSON, so it compares as the server will read it.
      const body = JSON.parse(jsonBody(changed)) as Item;
      // The tag of the read is no change: If-Match sends it. In the body the
      // server would read it as a second If-Match.
      if (Object.hasOwn(body, 'etag')) {
        if (body.etag !== current.data?.etag) {
          throw new FogError('modify() sends the etag of its own read. Leave etag out of what change returns.');
        }
        delete body.etag;
      }
      const fields = Object.keys(body);
      if (!fields.length) return current;
      const refused = fields.filter((field) => writable && !writable.includes(field));
      if (refused.length) throw new FogError(`Not writable: ${refused.join(', ')}. Return only what changes.`);
      if (!current.etag) throw new FogError('The answer has no ETag, so the change cannot be guarded.');
      try {
        return await patch(id, body, { ...options, ifMatch: current.etag });
      } catch (error) {
        if (!(error instanceof FogPreconditionFailedError)) throw error;
        if (!error.answerLost) {
          if (attempt >= preconditionRetries) throw error;
          current = await get(id, options);
          continue;
        }
        // An earlier attempt may have saved it. Look, and never call `change`
        // again: it could run on top of its own write.
        if (!fields.some((field) => masked.includes(field))) {
          const fresh = await get(id, options).catch(() => {
            options.signal?.throwIfAborted();
            return undefined;
          });
          if (fresh && fields.every((field) => isDeepStrictEqual(fresh.data?.[field], body[field]))) return fresh;
        }
        error.message += ' The change may have been saved: an earlier attempt got no answer.';
        throw error;
      }
    }
  };

export const buildResource = (transport: Transport, entry: ResourceEntry): object => {
  const methods: Record<string, unknown> = {};
  for (const [name, op] of Object.entries(entry.operations)) {
    const path = (id?: number, ids: unknown[] = []) => {
      let value = `${entry.path}${op.path}`;
      if (value.includes('{id}')) value = value.replace('{id}', pathId(id));
      for (const [index, name] of (op.pathParameters ?? []).entries()) {
        value = value.replace(`{${name}}`, pathId(ids[index]));
      }
      return value;
    };
    if (op.kind === 'list') {
      methods[name] = (...args: unknown[]) => {
        // A list of what belongs to one object takes the id of that object first.
        const id = op.id ? (args.shift() as number) : undefined;
        const [query = {}, options = {}] = args as [object?, CallOptions?];
        return pager(transport, path(id), query, options);
      };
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
        const ids = args.splice(0, op.pathParameters?.length ?? 0);
        const first = op.body === true ? args.shift() : undefined;
        const options = (args.shift() ?? {}) as MatchOptions & PostOptions & { body?: unknown };
        if (op.body === true && first === undefined) throw new FogError(`${name} needs a body.`);
        const body = op.body === 'option' ? options.body : first;
        const sent = op.multipart ? { form: body as Record<string, unknown> } : { body };
        return result(await transport.send(op.method, path(id, ids), { ...options, ...sent }));
      };
    }
  }

  const { get, patch } = methods as { get?: Get; patch?: Patch };
  if (get && patch) methods.modify = modifier(get, patch, entry);
  return methods;
};
