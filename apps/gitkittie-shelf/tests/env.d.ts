declare namespace Cloudflare {
  interface Exports {
    default: Fetcher;
  }
  interface Env {
    DB: D1Database;
    FILES: R2Bucket;
    URL_SIGNING_KEY: string;
    RETENTION_KEEP?: string;
    SIGNED_URL_TTL?: string;
    TEST_MIGRATIONS: never;
  }
}
