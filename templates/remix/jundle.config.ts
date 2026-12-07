import { remix } from "@jundle/remix";
import { tailwindcss } from "@jundle/tailwindcss";
import { defineConfig } from "jundle";
import { cjsToEsm } from "jundle/plugins/cjs-to-esm";

export default defineConfig({
  clientBundle: "browser",
  serverBundle: "node",
  bundles: {
    browser: {
      platform: "browser",
    },
    node: {
      platform: "node",
      entries: ["./src/render.tsx"],
      graph: {
        resolution: {
          externals: ["remix", "..."],
        },
      },
    },
  },
  plugins: [cjsToEsm(), remix(), tailwindcss()],
});
