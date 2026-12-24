// MIT License
// Copyright (c) 2026 FOG Project
//
// Compile-only checks of the public types. Never run.

import {
  FogClient, isKnownEvent, StaticToken, type FogEvent, type HostCreate, type HostPatch, type KnownFogEvent,
  type ListPage, type ProblemCode, type SnapinFilesUpload,
} from '../src/index.js';

export async function usage(token: string): Promise<void> {
  const fog = new FogClient({ baseUrl: 'https://fog.example.com/fog', credential: new StaticToken(token) });
  for await (const host of fog.hosts.list({ filter: { name: { like: 'lab*' } }, sort: ['name'] })) {
    // The server sends every field.
    const name: string = host.name;
    void name;
  }
  for await (const host of fog.hosts.list({ fields: ['name'] })) {
    const id: number = host.id;
    // @ts-expect-error a narrowed object may lack any other field
    const name: string = host.name;
    void [id, name];
  }
  const some = await fog.hosts.get(5, { fields: ['name'] });
  // @ts-expect-error a narrowed object may lack any other field
  export_(some.data.description);
  const host = await fog.hosts.get(5);
  export_(host.data.description);
  await fog.hosts.patch(5, { description: 'x' }, { ifMatch: host.etag });
  await fog.hosts.modify(5, (h) => ({ description: h.description + '!' }));
  await fog.hosts.startTask(5, { taskTypeId: 1 });
  await fog.webhooks.test(3);
  const maybe = await fog.hosts.get(5, { ifNoneMatch: '"a"' });
  if (!maybe.notModified) void maybe.data.id;
}

declare function export_(value: string): void;

export function deliveries(event: FogEvent): void {
  if (!isKnownEvent(event)) return;
  switch (event.type) {
    case 'host.created': {
      const id: number = event.data.hostId;
      void id;
      break;
    }
  }
}

export const known = (event: KnownFogEvent): string | undefined =>
  event.type === 'task.completed' ? String(event.data.taskId) : undefined;

// DT-1: a value the package does not know still types.
export const unknownCode: ProblemCode = 'ext.something_new';

// DT-5: read-only fields are not in the write types.
// @ts-expect-error createdTime is read-only
export const readOnlyInCreate: HostCreate = { name: 'a', createdTime: 'x' };
// @ts-expect-error id is read-only
export const readOnlyInPatch: HostPatch = { id: 5 };

// The upload takes one file under snapinFiles, or a list under snapinFiles[], never both.
export const oneFile: SnapinFilesUpload = { snapinFiles: new Blob([]) };
export const severalFiles: SnapinFilesUpload = { 'snapinFiles[]': [new Blob([])] };
// @ts-expect-error one of the two, not both
export const bothNames: SnapinFilesUpload = { snapinFiles: new Blob([]), 'snapinFiles[]': [new Blob([])] };
// @ts-expect-error a list goes under snapinFiles[]
export const listUnderOne: SnapinFilesUpload = { snapinFiles: [new Blob([])] };

// A boot PIN and an agent token have no version to compare.
export const noMatch = async (fog: FogClient): Promise<void> => {
  await fog.bootPins.delete(1);
  // @ts-expect-error no If-Match on this delete
  await fog.agentTokens.delete(1, { ifMatch: '"a"' });
};

// A page made by hand, such as in a test of a caller, needs no `extra`.
export const madePage = (headers: Headers): ListPage<number> =>
  ({ data: [1], total: 1, nextCursor: null, prevCursor: null, requestId: undefined, status: 200, headers });
