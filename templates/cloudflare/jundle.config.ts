import { cloudflare } from "@jundle/cloudflare";
import { defineConfig } from "jundle";

export default defineConfig({
  clientBundle: "browser",
  serverBundle: "worker",
  bundles: {
    browser: {},
    worker: {},
  },
  plugins: [cloudflare({ bundles: { worker: true } })],
  configureServer(server) {
    return () => {
      server.use(async (request) => {
        const url = new URL(request.url);
        if (url.pathname === "/.well-known/appspecific/com.chrome.devtools.json") {
          return Response.json({
            root: process.cwd(),
            uuid: crypto.randomUUID(),
          });
        }

        return server.runners.worker.fetch("./src/index.ts", request);
      });
    };
  },
});
