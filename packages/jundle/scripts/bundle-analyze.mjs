// Self-hosted: bundle the analyze entry (with the Sonda app
// inlined via a text import) using jundle itself.
import * as path from "node:path";
import { fileURLToPath } from "node:url";

import { build } from "../dist/node/mod.js";

const root = path.dirname(path.dirname(fileURLToPath(import.meta.url)));
await build({
  root,
  bundles: {
    main: {
      entries: ["./src/analyze.ts"],
      platform: "node",
      outDir: "dist/node",
      externals: [/^node:/],
    },
  },
});
