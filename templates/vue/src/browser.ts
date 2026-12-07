"use client-entry";

import { createWebHistory } from "vue-router";

import { createApp } from "./main.ts";

const { app, router } = createApp(createWebHistory());

router.isReady().then(() => {
  app.mount("#app");
});
