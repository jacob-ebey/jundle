import { tailwindcss } from "@jundle/tailwindcss";
import { vue } from "@jundle/vue";
import { defineConfig } from "jundle";
import { cjsToEsm } from "jundle/plugins/cjs-to-esm";

const externals = ["@hono/node-server", "hono", "remix", "..."];

export default defineConfig({
  mode: "development",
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
  plugins: [cjsToEsm(), vue(), tailwindcss()],
});
