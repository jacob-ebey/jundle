import { createSSRApp, type Component } from "vue";
import type { RouterHistory } from "vue-router";

import App from "./App.vue";
import { createRouterInstance } from "./router.ts";

export function createApp(history: RouterHistory, root: Component = App) {
  const app = createSSRApp(root);
  const router = createRouterInstance(history);
  app.use(router);
  return { app, router };
}
