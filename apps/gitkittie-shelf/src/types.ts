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

export const PLATFORMS: readonly Platform[] = ["ios", "macos"];
export const CHANNELS: readonly Channel[] = ["dev", "beta", "release"];

export interface Principal {
  tokenId: string;
  kind: TokenKind;
  name: string;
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
