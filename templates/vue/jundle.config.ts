import { tailwindcss } from "@jundle/tailwindcss";
import { vue } from "@jundle/vue";
import { defineConfig } from "jundle";
import { cjsToEsm } from "jundle/plugins/cjs-to-esm";

const externals = ["@hono/node-server", "hono", "remix", "..."];

export default defineConfig({
  clientBundle: "browser",
  serverBundle: "node",
  bundles: {
    browser: {
      graph: {
        resolution: {
          context: "vue-client",
        },
      },
    },
    node: {
      entries: ["./src/router-hono.ts", "./src/router-remix.ts"],
      graph: {
        resolution: {
          context: "vue-server",
          externals,
        },
        environments: {
          "vue-client": {
            context: "vue-client",
            externals,
          },
        },
      },
    },
  },
  plugins: [cjsToEsm(), vue(), tailwindcss()],
});
