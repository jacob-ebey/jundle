import { angular } from "@jundle/angular";
import { tailwindcss } from "@jundle/tailwindcss";
import { defineConfig } from "jundle";
import { cjsToEsm } from "jundle/plugins/cjs-to-esm";
import { nodeRunner } from "jundle/plugins/node-runner";

const externals = ["@hono/node-server", "hono", "remix", "rxjs", "tslib", "..."];

export default defineConfig({
  clientBundle: "browser",
  serverBundle: "node",
  bundles: {
    browser: {},
    node: {
      entries: ["./src/router-hono.ts", "./src/router-remix.ts"],
      graph: {
        resolution: {
          externals,
        },
      },
    },
  },
  plugins: [cjsToEsm(), angular(), tailwindcss(), nodeRunner({ bundles: ["node"] })],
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

        return server.runners.node.fetch("./src/router-hono.ts", request);
      });
    };
  },
});
