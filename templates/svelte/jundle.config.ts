import { svelte } from "@jundle/svelte";
import { tailwindcss } from "@jundle/tailwindcss";
import { defineConfig } from "jundle";
import { cjsToEsm } from "jundle/plugins/cjs-to-esm";
import { nodeRunner } from "jundle/plugins/node-runner";

const externals = ["@hono/node-server", "hono", "remix", "..."];

export default defineConfig({
  clientBundle: "browser",
  serverBundle: "node",
  bundles: {
    browser: {
      platform: "browser",
      graph: {
        resolution: {
          context: "svelte-client",
        },
      },
    },
    node: {
      platform: "node",
      entries: ["./src/router-hono.ts", "./src/router-remix.ts"],
      graph: {
        resolution: {
          context: "svelte-server",
          externals,
        },
      },
    },
  },
  plugins: [cjsToEsm(), svelte(), tailwindcss(), nodeRunner({ bundles: ["node"] })],
  configureServer(server) {
    return () => {
      server.use(async (request) => {
        return server.runners.node.fetch("./src/router-hono.ts", request);
      });
    };
  },
});
