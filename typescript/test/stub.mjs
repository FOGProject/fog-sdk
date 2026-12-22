// MIT License
// Copyright (c) 2026 FOG Project
//
// A scripted HTTP server and a clock that never really waits.

import { createServer } from 'node:http';
import { FogClient, StaticToken } from '../dist/index.js';

export const json = (status, body, headers = {}) => ({
  status,
  headers: { 'content-type': status >= 400 ? 'application/problem+json' : 'application/json', ...headers },
  body: JSON.stringify(body),
});

export const problem = (status, code, headers = {}, extra = {}) =>
  json(status, { type: 'about:blank', title: code, status, detail: `${code} happened`,
    instance: 'urn:fog:request:from-instance', code, ...extra }, headers);

export const page = (rows, nextCursor = null) =>
  json(200, { data: rows, page: { limit: 2, returned: rows.length, total: 3, nextCursor, prevCursor: null },
    links: { next: null, prev: null } });

export const hang = () => ({ hang: true });
export const drop = () => ({ drop: true });

// Each answer is a reply object or a function of the request. The last one
// repeats.
export async function stub(t, ...answers) {
  const requests = [];
  const waiting = [];
  const server = createServer((request, response) => {
    const chunks = [];
    request.on('data', (chunk) => chunks.push(chunk));
    request.on('end', async () => {
      const seen = { method: request.method, url: request.url, headers: request.headers,
        bytes: Buffer.concat(chunks) };
      seen.text = seen.bytes.toString('utf8');
      requests.push(seen);
      for (const resolve of waiting.splice(0)) resolve();
      let answer = answers[Math.min(requests.length, answers.length) - 1];
      if (typeof answer === 'function') answer = await answer(seen);
      if (answer.hang) return;
      if (answer.drop) return request.socket.destroy();
      response.writeHead(answer.status, answer.headers);
      response.end(answer.body);
    });
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  t.after(() => {
    server.closeAllConnections();
    server.close();
  });
  return {
    url: `http://127.0.0.1:${server.address().port}/fog`,
    requests,
    received: async (count) => {
      while (requests.length < count) await new Promise((resolve) => waiting.push(resolve));
    },
  };
}

export function fakeClock(start = 1_800_000_000_000) {
  const clock = {
    time: start,
    sleeps: [],
    timers: [],
    now: () => clock.time,
    sleep: async (ms, signal) => {
      signal?.throwIfAborted();
      clock.sleeps.push(ms);
      clock.time += ms;
    },
    timer: (ms, fire) => {
      const timer = { ms, fire };
      clock.timers.push(timer);
      return () => {};
    },
  };
  return clock;
}

export const client = (server, options = {}) =>
  new FogClient({
    baseUrl: server.url,
    allowHttp: true,
    credential: new StaticToken('fog_test'),
    random: () => 0,
    clock: fakeClock(),
    ...options,
  });
