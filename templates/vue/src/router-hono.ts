import { Hono } from "hono";
import { csrf } from "hono/csrf";

import { renderPage } from "./render.ts";
import About from "./routes/about.vue";
import Home from "./routes/home.vue";

const app = new Hono().use(csrf());

app.get("/", () => renderPage(Home, "Jundle Template"));
app.get("/about", () => renderPage(About, "About | Jundle Template"));

if (import.meta.env.DEV) {
  app.get("/.well-known/appspecific/com.chrome.devtools.json", () =>
    Response.json({
      root: process.cwd(),
      uuid: crypto.randomUUID(),
    }),
  );
}

export default app;
