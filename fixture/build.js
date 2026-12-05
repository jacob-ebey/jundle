import { build } from "jundle";
import { cjsToEsm } from "jundle/plugins/cjs-to-esm";
import { react } from "jundle/plugins/react";

const result = await build({
  clientBundle: "browser",
  serverBundle: "node",
  bundles: {
    browser: {
      sourceMaps: true,
      graph: {
        resolution: {
          context: "react-client",
          alias: {
            "react-dom/client": "react-dom/profiling",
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
        },
        environments: {
          "react-client": {
            context: "react-client",
          },
        },
      },
    },
  },
  plugins: [cjsToEsm(), react()],
});

// for (const [bundle, manifest] of Object.entries(result.manifest.bundles)) {
//   console.log(`=== ${bundle} (${manifest.outDir}) ===`);
//   for (const c of manifest.chunks) {
//     console.log(
//       `  ${c.file}${c.mapFile ? ` (+ ${c.mapFile})` : ""} [${c.modules.length} modules]${c.isEntry ? " entry" : ""}${c.isSplitPoint ? " split-point" : ""}`,
//     );
//     for (const m of c.modules) console.log(`    ${m}`);
//   }
//   for (const [serverEntry, clientChunks] of Object.entries(
//     manifest.clientChunksByServerEntry,
//   )) {
//     console.log(
//       `  client chunks for ${serverEntry}: ${clientChunks.join(", ")}`,
//     );
//   }
// }

// const server = await import("./dist/node/server.js");
// const response = await server.default.fetch(new Request("http://localhost:3000/"));
// console.log(await response.text());
