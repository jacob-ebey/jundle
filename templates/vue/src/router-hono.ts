import { Hono } from "hono";
import { csrf } from "hono/csrf";

import { render } from "./render.ts";

const app = new Hono().use(csrf());

app.get("*", (c) => render(new URL(c.req.url).pathname));

if (import.meta.env.DEV) {
  app.get("/.well-known/appspecific/com.chrome.devtools.json", () =>
    Response.json({
      root: process.cwd(),
      uuid: crypto.randomUUID(),
    }),
  );
}

export default app;
