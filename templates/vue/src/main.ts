import { createSSRApp } from "vue";
import type { RouterHistory } from "vue-router";

import App from "./App.vue";
import { createRouterInstance } from "./router.ts";

export function createApp(history: RouterHistory) {
  const app = createSSRApp(App);
  const router = createRouterInstance(history);
  app.use(router);
  return { app, router };
}
