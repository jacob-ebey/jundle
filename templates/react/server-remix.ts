import { createServer } from "node:http";
import * as zlib from "node:zlib";

import { compression } from "remix/middleware/compression";
import { staticFiles } from "remix/middleware/static";
import { isCompressibleMimeType } from "remix/mime";
import { createRequestListener } from "remix/node-fetch-server";
import { createRouter } from "remix/router";

import build from "#router-remix";

function isStreamingType(response: Response): boolean {
  const type = response.headers.get("Content-Type")?.split(";", 1)[0].trim().toLowerCase();

  return (
    !!type &&
    (!!type.match(/text\/html/) ||
      !!type.match(/text\/event-stream/) ||
      !!type.match(/text\/x-component/))
  );
}

const router = createRouter({
  middleware: [
    compression({
      filterMediaType(type) {
        return isCompressibleMimeType(type) || type === "text/html" || type === "text/x-component";
      },

      zlib(response) {
        return isStreamingType(response) ? { flush: zlib.constants.Z_SYNC_FLUSH } : {};
      },

      brotli(response) {
        return isStreamingType(response) ? { flush: zlib.constants.BROTLI_OPERATION_FLUSH } : {};
      },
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
