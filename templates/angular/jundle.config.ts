import { angular } from "@jundle/angular";
import { tailwindcss } from "@jundle/tailwindcss";
import { defineConfig } from "jundle";
import { cjsToEsm } from "jundle/plugins/cjs-to-esm";

const externals = ["@angular", "@hono/node-server", "hono", "remix", "rxjs", "tslib", "..."];

export default defineConfig({
  clientBundle: "browser",
  serverBundle: "node",
  bundles: {
    browser: {
      platform: "browser",
    },
    node: {
      platform: "node",
      entries: ["./src/router-hono.ts", "./src/router-remix.ts"],
      graph: {
        resolution: {
          externals,
        },
      },
    },
  },
  plugins: [cjsToEsm(), angular(), tailwindcss()],
});
