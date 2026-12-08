"use client-entry";

import { createHead, UnheadContextKey } from "@unhead/svelte/client";
import { hydrate } from "svelte";

import App from "./App.svelte";
import { resolveRoute } from "./router.ts";

const { component, title } = await resolveRoute(location.pathname);
const context = new Map([[UnheadContextKey, createHead()]]);
hydrate(App, {
  target: document.getElementById("app")!,
  props: { component, title },
  context,
});
