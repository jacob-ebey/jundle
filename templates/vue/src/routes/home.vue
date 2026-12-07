<script setup lang="ts">
import Counter from "../components/counter.vue";
</script>

<template>
  <main class="m-6 font-mono">
    <h1 class="text-4xl font-bold tracking-tight">Jundle Vue</h1>
    <p>Hello world!</p>
    <Counter :initial-count="0" />
    <RouterLink to="/about" class="mt-4 inline-block underline">About page</RouterLink>
  </main>
</template>
