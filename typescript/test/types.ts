// MIT License
// Copyright (c) 2026 FOG Project
//
// Compile-only checks of the public types. Never run.

import {
  FogClient, StaticToken, type HostCreate, type HostPatch, type ProblemCode,
} from '../src/index.js';

export async function usage(token: string): Promise<void> {
  const fog = new FogClient({ baseUrl: 'https://fog.example.com/fog', credential: new StaticToken(token) });
  for await (const host of fog.hosts.list({ filter: { name: { like: 'lab*' } }, sort: ['name'] })) {
    const name: string | undefined = host.name;
    void name;
  }
  const host = await fog.hosts.get(5);
  await fog.hosts.patch(5, { description: 'x' }, { ifMatch: host.etag });
  await fog.hosts.modify(5, (h) => ({ description: h.description + '!' }));
  await fog.hosts.startTask(5, { taskTypeId: 1 });
  await fog.webhooks.test(3);
  const maybe = await fog.hosts.get(5, { ifNoneMatch: '"a"' });
  if (!maybe.notModified) void maybe.data.id;
}

// DT-1: a value the package does not know still types.
export const unknownCode: ProblemCode = 'ext.something_new';

// DT-5: read-only fields are not in the write types.
// @ts-expect-error createdTime is read-only
export const readOnlyInCreate: HostCreate = { name: 'a', createdTime: 'x' };
// @ts-expect-error id is read-only
export const readOnlyInPatch: HostPatch = { id: 5 };
