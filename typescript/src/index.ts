// MIT License
// Copyright (c) 2026 FOG Project
//
// Preview: the v2 API, and this package, can change without notice.

import { preview } from './generated/rules.js';

if (preview && !process.env.FOG_SDK_SILENCE_PREVIEW) {
  process.emitWarning(
    '@fogproject/sdk is a preview. FOG API v2 can change. Set FOG_SDK_SILENCE_PREVIEW=1 to silence this.',
    'FogPreviewWarning');
}

export * from './core/client.js';
export * from './core/credentials.js';
export * from './core/errors.js';
export * from './core/resource.js';
export * from './core/webhooks.js';
export { VERSION } from './core/version.js';
export { systemClock, type Clock } from './core/transport.js';
export type * from './generated/resources.js';
export type * from './generated/types.js';
