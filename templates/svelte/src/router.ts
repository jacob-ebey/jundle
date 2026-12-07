import type { Component } from "svelte";

export type Route = {
  title: string;
  load: () => Promise<{ default: Component }>;
};

export const routes: Record<string, Route> = {
  "/": {
    title: "Jundle Template",
    load: () => import("./routes/home.svelte"),
  },
  "/about": {
    title: "About | Jundle Template",
    load: () => import("./routes/about.svelte"),
  },
};

export async function resolveRoute(
  pathname: string,
): Promise<{ title: string; component: Component }> {
  const route = routes[pathname] ?? routes["/"];
  const { default: component } = await route.load();
  return { title: route.title, component };
}
