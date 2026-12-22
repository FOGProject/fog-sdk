// MIT License
// Copyright (c) 2026 FOG Project

/** The SDK's own version. A test holds it equal to package.json. */
export const VERSION = '0.1.0-preview.1';

export const userAgent = (appId?: string): string =>
  `${appId ? `${appId} ` : ''}fog-sdk-typescript/${VERSION} node/${process.versions.node} ` +
  `(${process.platform} ${process.arch})`;
