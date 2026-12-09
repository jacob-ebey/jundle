import { createRouter, type RouterContext } from "remix/router";
import { cop } from "remix/middleware/cop";

import { render } from "./render.tsx";

const router = createRouter({
  middleware: [cop()],
} as const);

router.get("*", ({ request }) => render(new URL(request.url).pathname));

export type AppContext = RouterContext<typeof router>;

declare module "remix" {
  interface RouterTypes {
    context: AppContext;
  }
}

export default router;
