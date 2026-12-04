import { build } from "jundle";
import { cjsToEsm } from "jundle/plugins/cjs-to-esm";

const result = await build({
  bundles: {
    browser: {
      entries: ["./src/index.jsx"],
      platform: "browser",
      sourceMaps: true,
      graph: {
        resolution: {
          extensions: [".js", ".jsx", ".json", ".node"],
        },
      },
    },
  },
  plugins: [cjsToEsm()],
});

const manifest = result.manifest.bundles.browser;
const modules = manifest.chunks.reduce((n, c) => n + c.modules.length, 0);
console.log(`${modules} modules, ${manifest.chunks.length} chunks`);
