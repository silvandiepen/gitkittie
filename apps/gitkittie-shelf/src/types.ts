export interface Env {
  DB: D1Database;
  FILES: R2Bucket;
  /** Worker secret: HMAC key for signed install/download URLs. */
  URL_SIGNING_KEY: string;
  /** Newest builds kept per app + channel + platform. */
  RETENTION_KEEP?: string;
  /** Lifetime of a signed URL in seconds. */
  SIGNED_URL_TTL?: string;
}

export type Platform = "ios" | "macos";
export type Channel = "dev" | "beta" | "release";
export type TokenKind = "push" | "device";
/** What a device signed in from. `other` is a browser we could not place (Windows, Linux, a script). */
export type DevicePlatform = "ios" | "macos" | "other";
export const DEVICE_PLATFORMS: readonly DevicePlatform[] = ["ios", "macos", "other"];

export const PLATFORMS: readonly Platform[] = ["ios", "macos"];
export const CHANNELS: readonly Channel[] = ["dev", "beta", "release"];

export interface Principal {
  tokenId: string;
  kind: TokenKind;
  name: string;
  /** Push tokens always manage; a device manages only if its login link said so. */
  manage: boolean;
  /** Set for devices at sign-in; null for push tokens and for devices from before migration 0002. */
  platform: DevicePlatform | null;
}

export interface Build {
  id: string;
  app: string;
  channel: Channel;
  platform: Platform;
  version: string;
  build_number: string;
  bundle_id: string;
  branch: string | null;
  commit: string | null;
  filename: string;
  size: number;
  sha256: string;
  r2_key: string;
  created_at: number;
  created_by: string | null;
  notes: string | null;
}

export interface App {
  id: string;
  name: string;
  bundle_id: string;
  platforms: string;
  has_icon: number;
  created_at: number;
}

export interface AppVars {
  principal: Principal | null;
}

export type AppEnv = { Bindings: Env; Variables: AppVars };
