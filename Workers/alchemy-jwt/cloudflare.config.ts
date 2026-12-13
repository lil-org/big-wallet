import { bindings, defineConfig } from "cf/config";
import * as entrypoint from "./src/index.ts" with { type: "cf-worker" };

export default defineConfig({
  accountId: "e25f90fc073ea309b54b8b5144bf28e0",
  worker: {
    name: "alchemy-jwt-proxy",
    entrypoint,
    compatibilityDate: "2026-07-18",
    compatibilityFlags: ["nodejs_compat"],
    workersDev: false,
    previewUrls: false,
    domains: [
      { hostname: "api.lil.org", production: true, previews: false },
    ],
    env: {
      ALCHEMY_KEY_ID: bindings.text("3548436c-9bdb-4f3a-b1e8-ff9d01450110"),
      JWT_TTL_SECONDS: bindings.text("21600"),
      ALCHEMY_JWT_PRIVATE_KEY: bindings.secret(),
      ALCHEMY_JWT_REQUEST_PROOF_KEY: bindings.secret(),
      CF_VERSION_METADATA: bindings.versionMetadata(),
    },
    observability: {
      enabled: true,
      logs: {
        enabled: true,
        headSamplingRate: 1,
        invocationLogs: false,
      },
      traces: { enabled: false },
    },
  },
});
