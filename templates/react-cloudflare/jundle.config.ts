import { cloudflare } from "@jundle/cloudflare";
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
    cloudflare({
      bundles: { worker: true },
      unsafeEvalBinding: "__JUNDLE_UNSAFE_EVAL_BINDING__",
    }),
  ],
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

        return server.runners.worker.fetch("./src/router.tsx", request);
      });
    };
  },
});
