// MIT License
// Copyright (c) 2026 FOG Project

import { createHmac, timingSafeEqual } from 'node:crypto';
import { rules } from '../generated/rules.js';
import { checkNumber } from './check.js';
import { FogWebhookSignatureError } from './errors.js';

export interface FogEvent {
  id: string;
  type: string;
  occurredAt: string;
  data: unknown;
  [field: string]: unknown;
}

export interface VerifyOptions {
  /** Seconds, in the past and in the future. The default is 300. */
  tolerance?: number;
  /** Seconds since the epoch, to check a stored delivery. The default is now. */
  now?: number;
  /** @internal Test hook. */
  compare?: (a: Uint8Array, b: Uint8Array) => boolean;
}

export type WebhookHeaders = Headers | Record<string, string | string[] | undefined>;

const header = (headers: WebhookHeaders, name: string): string => {
  let value: unknown;
  if (headers instanceof Headers) value = headers.get(name);
  else {
    const wanted = name.toLowerCase();
    value = Object.entries(headers).find(([key]) => key.toLowerCase() === wanted)?.[1];
  }
  if (typeof value !== 'string' || !value) {
    throw new FogWebhookSignatureError('headers', `The ${name} header is missing.`);
  }
  return value;
};

/**
 * Checks a delivery and returns the event. Pass the body bytes as they
 * arrived, not a parsed and reprinted copy.
 */
export function verifyWebhook(
  rawBody: string | Uint8Array,
  headers: WebhookHeaders,
  secrets: string | string[],
  options: VerifyOptions = {},
): FogEvent {
  const { tolerance = rules.webhook.toleranceSeconds, compare = timingSafeEqual } = options;
  const now = options.now ?? Math.floor(Date.now() / 1000);
  // NaN would let any timestamp through.
  checkNumber('tolerance', tolerance);
  checkNumber('now', now);
  const timestamp = header(headers, 'X-FOG-Timestamp');
  const delivery = header(headers, 'X-FOG-Delivery');
  const signature = header(headers, 'X-FOG-Signature');
  const keys = [secrets].flat().filter(Boolean);
  if (!keys.length) throw new FogWebhookSignatureError('secret', 'No secret was given.');
  if (!/^\d+$/.test(timestamp) || Math.abs(now - Number(timestamp)) > tolerance) {
    throw new FogWebhookSignatureError('timestamp', 'The timestamp is outside the tolerance.');
  }
  const body = Buffer.from(rawBody);
  const signed = Buffer.concat([Buffer.from(`${timestamp}.${delivery}.`), body]);
  const given = signature
    .split(',')
    .map((part) => /^v1=([0-9a-fA-F]{64})$/.exec(part.trim())?.[1])
    .filter((hex) => hex !== undefined)
    .map((hex) => Buffer.from(hex, 'hex'));
  let passed = false;
  for (const key of keys) {
    const expected = createHmac('sha256', key).update(signed).digest();
    // Every pair is compared, so the time does not tell which one matched.
    for (const candidate of given) {
      if (compare(candidate, expected)) passed = true;
    }
  }
  if (!passed) throw new FogWebhookSignatureError('signature', 'No signature matches.');
  try {
    return JSON.parse(body.toString('utf8')) as FogEvent;
  } catch {
    throw new FogWebhookSignatureError('body', 'The signed body is not JSON.');
  }
}
