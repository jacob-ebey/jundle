import * as zlib from "node:zlib";

import { serve } from "@hono/node-server";
import { serveStatic } from "@hono/node-server/serve-static";
import { Hono } from "hono";
import { compress } from "hono-compress";

import build from "#router-hono";

const app = new Hono();
app.use(
  compress({
    node: true,
    gzipOptions: {
      flush: zlib.constants.Z_SYNC_FLUSH,
    },
    deflateOptions: {
      flush: zlib.constants.Z_SYNC_FLUSH,
    },
    brotliOptions: {
      flush: zlib.constants.BROTLI_OPERATION_FLUSH,
    },
    zstdOptions: {
      flush: zlib.constants.ZSTD_e_flush,
    },
  }),
);
app.use(
  serveStatic({
    root: "./dist/browser",
    onFound: (_, c) => {
      c.header("Cache-Control", "public, max-age=31536000, immutable");
    },
  }),
);
app.all("*", (c) => build.fetch.call(build, c.req.raw));

serve(app);
