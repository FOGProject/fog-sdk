// MIT License
// Copyright (c) 2026 FOG Project

import { VERSION } from './version.gen.js';

/** The SDK's own version, from package.json. */
export { VERSION };

export const userAgent = (appId?: string): string =>
  `${appId ? `${appId} ` : ''}fog-sdk-typescript/${VERSION} node/${process.versions.node} ` +
  `(${process.platform} ${process.arch})`;
