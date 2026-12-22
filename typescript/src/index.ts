// MIT License
// Copyright (c) 2026 FOG Project
//
// Preview: the v2 API, and this package, can change without notice.
//
// Every public name is listed here or is a generated type. Nothing else is.

import { preview } from './generated/rules.js';

if (preview && !process.env.FOG_SDK_SILENCE_PREVIEW) {
  process.emitWarning(
    '@fogproject/sdk is a preview. FOG API v2 can change. Set FOG_SDK_SILENCE_PREVIEW=1 to silence this.',
    'FogPreviewWarning');
}

export { FogClient, type FogClientOptions, type RequestOptions } from './core/client.js';
export { ClientCredentials, StaticToken, type Credential, type TokenContext } from './core/credentials.js';
export {
  FogApiError,
  FogAuthenticationError,
  FogConflictError,
  FogConnectionError,
  FogError,
  FogIdempotencyError,
  FogNotFoundError,
  FogPermissionError,
  FogPluginError,
  FogPreconditionFailedError,
  FogRateLimitError,
  FogRequestError,
  FogServerError,
  FogTimeoutError,
  FogValidationError,
  FogWebhookSignatureError,
  type ApiErrorFields,
  type WebhookFailure,
} from './core/errors.js';
export type {
  CallOptions,
  CreateMethods,
  DeleteMethods,
  GetMethods,
  GetOptions,
  Item,
  ListMethods,
  ListPage,
  ListQuery,
  MatchOptions,
  ModifyMethods,
  ModifyOptions,
  Narrowed,
  NotModified,
  Pager,
  PatchMethods,
  PostOptions,
  ReplaceMethods,
  Result,
  UntypedResource,
} from './core/resource.js';
export { verifyWebhook, type VerifyOptions, type WebhookHeaders } from './core/webhooks.js';
export { VERSION } from './core/version.js';
export { isKnownEvent } from './generated/events.js';
export type * from './generated/resources.js';
export type * from './generated/types.js';
