import { createRouter, type RouterHistory } from "vue-router";

export function createRouterInstance(history: RouterHistory) {
  return createRouter({
    history,
    routes: [
      {
        path: "/",
        component: () => import("./routes/home.vue"),
        meta: { title: "Jundle Template" },
      },
      {
        path: "/about",
        component: () => import("./routes/about.vue"),
        meta: { title: "About | Jundle Template" },
      },
    ],
  });
}
