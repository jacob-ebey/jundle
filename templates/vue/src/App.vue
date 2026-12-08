<script setup lang="ts">
import { useHead } from "@unhead/vue";
import { computed } from "vue";
import { useRoute } from "vue-router";

const route = useRoute();
const title = computed(() => (route.meta.title as string) ?? "Jundle Template");

useHead({
  htmlAttrs: { lang: "en" },
  title,
  meta: [
    { charset: "utf8" },
    { name: "viewport", content: "width=device-width, initial-scale=1.0" },
  ],
});
</script>

<template>
  <RouterView />
</template>
