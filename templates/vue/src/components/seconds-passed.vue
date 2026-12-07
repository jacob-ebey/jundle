<script setup lang="ts">
import { onMounted, onUnmounted, ref } from "vue";

const seconds = ref(0);
let interval: ReturnType<typeof setInterval> | undefined;

onMounted(() => {
  interval = setInterval(() => seconds.value++, 1000);
});

onUnmounted(() => {
  clearInterval(interval);
});
</script>

<template>
  <span>{{ seconds }}</span>
</template>
