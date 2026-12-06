import { defineConfig } from "jundle";
import { cjsToEsm } from "jundle/plugins/cjs-to-esm";
import { react } from "jundle/plugins/react";

const externals = ["@hono/node-server", "hono", "..."];

export default defineConfig({
  clientBundle: "browser",
  serverBundle: "node",
  bundles: {
    browser: {
      graph: {
        resolution: {
          context: "react-client",
          alias: {
            "react-dom/client$": "react-dom/profiling",
          },
        },
      },
    },
    node: {
      entries: ["./src/server.tsx"],
      graph: {
        resolution: {
          conditions: ["react-server", "..."],
          context: "react-server",
          externals,
        },
        environments: {
          "react-client": {
            context: "react-client",
            externals,
          },
        },
      },
    },
  },
  plugins: [cjsToEsm(), react()],
});
