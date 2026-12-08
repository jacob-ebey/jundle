"use client-entry";

import { createStreamableHead } from "@unhead/vue/stream/client";
import { createWebHistory } from "vue-router";

import { createApp } from "./main.ts";

const { app, router } = createApp(createWebHistory());
const head = createStreamableHead();
if (!head) throw new Error("Unhead streaming bootstrap state is missing");
app.use(head);

router.isReady().then(() => {
  app.mount("#app");
});
