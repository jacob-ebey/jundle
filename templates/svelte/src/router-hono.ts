import { Hono } from "hono";
import { csrf } from "hono/csrf";

import { renderPage as render } from "./render.ts";

const app = new Hono().use(csrf());

if (import.meta.env.DEV) {
  app.get("/.well-known/appspecific/com.chrome.devtools.json", () =>
    Response.json({
      root: process.cwd(),
      uuid: crypto.randomUUID(),
    }),
  );
}

app.get("*", (c) => render(new URL(c.req.url).pathname));

export default app;
