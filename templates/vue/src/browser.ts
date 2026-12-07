"use client-entry";

import { createSSRApp } from "vue";

import About from "./routes/about.vue";
import Home from "./routes/home.vue";

const routes: Record<string, unknown> = {
  "/": Home,
  "/about": About,
};

const page = routes[location.pathname] ?? Home;

// Hydrate the server-rendered markup in #app.
createSSRApp(page as never).mount("#app");
