"use client-entry";

import { hydrate } from "svelte";

import App from "./App.svelte";
import { resolveRoute } from "./router.ts";

const { component } = await resolveRoute(location.pathname);
hydrate(App, {
  target: document.getElementById("app")!,
  props: { component },
});
