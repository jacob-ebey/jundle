<script lang="ts">
  import { onMount } from "svelte";

  let seconds = $state(0);
  onMount(() => {
    const interval = setInterval(() => seconds++, 1000);
    return () => clearInterval(interval);
  });
</script>

({seconds}s)
