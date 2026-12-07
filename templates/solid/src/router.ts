import { createRouter, defineRoutes, memoryHistory } from "@solidjs/router";
import { lazy } from "solid-js";

export const routes = defineRoutes([
  {
    path: "/",
    component: lazy(() => import("./routes/home.tsx")),
    info: { title: "Jundle Template" },
  },
  {
    path: "/about",
    component: lazy(() => import("./routes/about.tsx")),
    info: { title: "About | Jundle Template" },
  },
]);

export const Router = createRouter({ routes });

export function createServerRouter(url: string) {
  return createRouter({ routes, history: memoryHistory(url) });
}

export function titleFor(url: string): string {
  const match = Router.match(url)?.at(-1);
  return (match?.info?.title as string) ?? "Jundle Template";
}
