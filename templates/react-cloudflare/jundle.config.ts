import { cloudflareRunner } from "@jundle/cloudflare";
import { tailwindcss } from "@jundle/tailwindcss";
import { defineConfig } from "jundle";
import { cjsToEsm } from "jundle/plugins/cjs-to-esm";
import { react } from "jundle/plugins/react";

export default defineConfig({
  clientBundle: "browser",
  serverBundle: "worker",
  bundles: {
    browser: {
      graph: {
        resolution: {
          context: "react-client",
        },
      },
    },
    worker: {
      entries: ["./src/router.tsx"],
      platform: "node",
      graph: {
        resolution: {
          conditions: ["react-server", "..."],
          context: "react-server",
        },
        environments: {
          "react-client": {
            context: "react-client",
          },
        },
      },
    },
  },
  plugins: [
    cjsToEsm(),
    react(),
    tailwindcss(),
    cloudflareRunner({
      bundles: { worker: true },
      unsafeEvalBinding: "__JUNDLE_UNSAFE_EVAL_BINDING__",
    }),
  ],
  configureServer(server) {
    return () => {
      server.use(async (request) => {
        return server.runners.worker.fetch("./src/router.tsx", request);
      });
    };
  },
});
