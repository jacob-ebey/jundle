import { createRouter, type RouterContext } from "remix/router";
import { cop } from "remix/middleware/cop";

import { renderPage } from "./render.ts";
import About from "./routes/about.vue";
import Home from "./routes/home.vue";

const router = createRouter({
  middleware: [cop()],
} as const);

router.get("/", () => renderPage(Home, "Jundle Template"));
router.get("/about", () => renderPage(About, "About | Jundle Template"));

if (import.meta.env.DEV) {
  router.get("/.well-known/appspecific/com.chrome.devtools.json", () =>
    Response.json({
      root: process.cwd(),
      uuid: crypto.randomUUID(),
    }),
  );
}

export type AppContext = RouterContext<typeof router>;

declare module "remix" {
  interface RouterTypes {
    context: AppContext;
  }
}

export default router;
