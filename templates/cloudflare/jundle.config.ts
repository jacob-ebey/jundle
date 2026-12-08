import { cloudflareRunner } from "@jundle/cloudflare";
import { defineConfig } from "jundle";

export default defineConfig({
  clientBundle: "browser",
  serverBundle: "worker",
  bundles: {
    browser: {
      platform: "browser",
    },
    worker: {},
  },
  plugins: [cloudflareRunner({ bundles: { worker: true } })],
  configureServer(server) {
    return () => {
      server.use(async (request) => {
        return server.runners.worker.fetch("./src/index.ts", request);
      });
    };
  },
});
