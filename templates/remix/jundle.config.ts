import { remix } from "@jundle/remix";
import { tailwindcss } from "@jundle/tailwindcss";
import { defineConfig } from "jundle";
import { cjsToEsm } from "jundle/plugins/cjs-to-esm";
import { nodeRunner } from "jundle/plugins/node-runner";

export default defineConfig({
  mode: "development",
  clientBundle: "browser",
  serverBundle: "node",
  bundles: {
    browser: {
      platform: "browser",
    },
    node: {
      platform: "node",
      entries: ["./src/router.tsx"],
      graph: {
        resolution: {
          externals: ["remix", "..."],
        },
      },
    },
  },
  plugins: [cjsToEsm(), remix(), tailwindcss(), nodeRunner({ bundles: ["node"] })],
  configureServer(server) {
    return () => {
      server.use(async (request) => {
        return server.runners.node.fetch("./src/router.tsx", request);
      });
    };
  },
});
