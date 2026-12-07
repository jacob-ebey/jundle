<script setup lang="ts">
import { ref } from "vue";

const props = withDefaults(defineProps<{ initialCount?: number }>(), {
  initialCount: 0,
});

const count = ref(props.initialCount);
</script>

<template>
  <div class="counter -mx-4 mt-4 rounded-sm border border-dashed border-blue-400 p-4">
    <div>Count: {{ count }}</div>
    <button
      type="button"
      class="rounded-xs bg-black px-2 py-0.5 text-sm text-white"
      @click="count--"
    >
      Decrement
    </button>
    {{ " " }}
    <button
      type="button"
      class="rounded-xs bg-black px-2 py-0.5 text-sm text-white"
      @click="count++"
    >
      Increment
    </button>
  </div>
</template>

<style scoped>
.counter {
  font-variant-numeric: tabular-nums;
}
</style>
