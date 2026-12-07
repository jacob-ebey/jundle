<script lang="ts">
  let { initialCount = 0 }: { initialCount?: number } = $props();
  let count = $state(initialCount);
</script>

<div class="counter -mx-4 mt-4 rounded-sm border border-dashed border-orange-400 p-4">
  <div>Count: {count}</div>
  <button
    type="button"
    class="rounded-xs bg-black px-2 py-0.5 text-sm text-white"
    onclick={() => count--}
  >
    Decrement
  </button>
  {" "}
  <button
    type="button"
    class="rounded-xs bg-black px-2 py-0.5 text-sm text-white"
    onclick={() => count++}
  >
    Increment
  </button>
</div>

<style>
  .counter {
    font-variant-numeric: tabular-nums;
  }
</style>
