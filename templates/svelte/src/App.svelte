<script lang="ts">
  import { onMount } from "svelte";
  import type { Component } from "svelte";

  import { resolveRoute } from "./router.ts";

  let { component: initial }: { component: Component } = $props();
  let Route = $state(initial);

  onMount(() => {
    const navigate = async (pathname: string) => {
      const route = await resolveRoute(pathname);
      Route = route.component;
      document.title = route.title;
    };
    const onClick = (event: MouseEvent) => {
      const anchor = (event.target as Element).closest("a");
      if (!anchor || anchor.origin !== location.origin) return;
      event.preventDefault();
      history.pushState(null, "", anchor.pathname);
      void navigate(anchor.pathname);
    };
    const onPopState = () => void navigate(location.pathname);
    document.addEventListener("click", onClick);
    addEventListener("popstate", onPopState);
    return () => {
      document.removeEventListener("click", onClick);
      removeEventListener("popstate", onPopState);
    };
  });
</script>

<Route />
