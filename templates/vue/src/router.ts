import { createRouter, type RouterHistory } from "vue-router";

import About from "./routes/about.vue";
import Home from "./routes/home.vue";

export function createRouterInstance(history: RouterHistory) {
  return createRouter({
    history,
    routes: [
      { path: "/", component: Home, meta: { title: "Jundle Template" } },
      {
        path: "/about",
        component: About,
        meta: { title: "About | Jundle Template" },
      },
    ],
  });
}
