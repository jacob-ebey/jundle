<script setup lang="ts">
import { defineAsyncComponent } from "vue";

import Counter from "../components/counter.vue";

const SecondsPassed = defineAsyncComponent(
  () => import("../components/seconds-passed.vue"),
);
</script>

<template>
  <main class="m-6 font-mono">
    <h1 class="text-4xl font-bold tracking-tight">About Jundle</h1>
    <p>The multi-graph bundler</p>
    <Counter :initial-count="0" />
    <RouterLink to="/" class="mt-4 inline-block underline">
      Return home&nbsp;
      <SecondsPassed />
    </RouterLink>
  </main>
</template>
