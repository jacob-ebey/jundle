import "server-only";

import { reactActions, reactRenderer } from "@jundle/rsc/hono";
import { Hono } from "hono";
import { csrf } from "hono/csrf";

import "./browser.tsx";
import "./styles.css";

import { Document } from "./components/document.tsx";
import { About } from "./routes/about.tsx";
import { Home } from "./routes/home.tsx";

const app = new Hono()
  .use(csrf())
  .use(reactActions(), reactRenderer(Document), async (c, next) => {
    const nonce = crypto.randomUUID();
    c.set(
      "csp",
      `script-src 'self' 'nonce-${nonce}'; style-src 'self' 'nonce-${nonce}' https://fonts.googleapis.com; font-src 'self' 'nonce-${nonce}' https://fonts.gstatic.com`,
    );
    c.set("nonce", nonce);
    await next();
  });

app.all("/", async (c) => c.render(<Home />));
app.all("/about", async (c) => c.render(<About />));

export default app;
