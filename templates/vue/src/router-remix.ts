import { createRouter, type RouterContext } from "remix/router";
import { cop } from "remix/middleware/cop";

import { render } from "./render.ts";

const router = createRouter({
  middleware: [cop()],
} as const);

router.get("*", ({ request }) => render(new URL(request.url).pathname));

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
