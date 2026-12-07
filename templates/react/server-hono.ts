import { serve } from "@hono/node-server";
import { serveStatic } from "@hono/node-server/serve-static";
import { Hono } from "hono";
import { compress } from "hono/compress";

import build from "#router-hono";

const app = new Hono();
app.use(
  compress({
    // contentTypeFilter: (contentType) =>
    //   !contentType.match(/\btext\/html\b/) && !contentType.match(/\btext\/x-component\b/),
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
