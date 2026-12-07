import { serve } from "remix/node-fetch-server";

import { router } from "./dist/node/render.js";

const port = process.env.PORT ? Number.parseInt(process.env.PORT, 10) : 3000;

const server = await serve({
  port,
  fetch: router.fetch,
});

console.log(`Server listening on http://localhost:${server.port}`);
