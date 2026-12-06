import { createServer } from "node:http";
import { createRequestListener } from "remix/node-fetch-server";
import { createRouter } from "remix/router";
import { compression } from "remix/middleware/compression";
import { staticFiles } from "remix/middleware/static";

import build from "#router-remix";

const router = createRouter({
  middleware: [
    compression({
      // filterMediaType: (contentType) =>
      //   !contentType.match(/\btext\/html\b/) &&
      //   !contentType.match(/\btext\/x-component\b/),
    }),
    staticFiles("./dist/browser"),
  ],
});

router.route("ANY", "*", (c) => build.fetch(c.request));

const server = createServer(
  createRequestListener((request) => {
    return router.fetch(request);
  }),
);

server.listen(3000);
