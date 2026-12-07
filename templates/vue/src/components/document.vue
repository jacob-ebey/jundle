<script setup lang="ts">
import { computed } from "vue";
import { useRoute } from "vue-router";

import App from "../App.vue";

const route = useRoute();
const title = computed(
  () => (route.meta.title as string) ?? "Jundle Template",
);
</script>

<template>
  <html lang="en">
    <head>
      <meta charset="utf8" />
      <meta name="viewport" content="width=device-width, initial-scale=1.0" />
      <title>{{ title }}</title>
    </head>
    <body>
      <div id="app"><App /></div>
    </body>
  </html>
</template>
