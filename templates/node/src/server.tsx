import "server-only";

import { Hono } from "hono";
import { csrf } from "hono/csrf";

import "./browser.tsx";
import "./styles.css";

import { reactRenderer } from "./framework/hono.ts";
import { callAction } from "./framework/rsc.tsx";
import { Home } from "./routes/home.tsx";
import { createMiddleware } from "hono/factory";

const app = new Hono()
  .use(csrf())
  .use(reactRenderer())
  .use(
    createMiddleware<{
      Variables: {
        csp: string;
        nonce: string;
      };
    }>(async (c, next) => {
      const nonce = crypto.randomUUID();
      c.set(
        "csp",
        `script-src 'self' 'nonce-${nonce}'; style-src 'self' 'nonce-${nonce}';`,
      );
      c.set("nonce", nonce);
      await next();
    }),
  );

app.all("/", async (c) => {
  const actionResult = await callAction(c.req.raw);
  return c.render(<Home />, actionResult);
});

export default app;
