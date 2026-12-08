<script lang="ts">
  import { useHead } from "@unhead/svelte";
  import { onMount } from "svelte";
  import type { Component } from "svelte";

  import { resolveRoute } from "./router.ts";

  let { component: initial, title: initialTitle }: { component: Component; title: string } =
    $props();
  let Route = $state(initial);
  let title = $state(initialTitle);

  useHead({
    htmlAttrs: { lang: "en" },
    meta: [
      { charset: "utf8" },
      { name: "viewport", content: "width=device-width, initial-scale=1.0" },
    ],
  });
  const head = useHead({ title: initialTitle });
  $effect(() => {
    head.patch({ title });
  });

  onMount(() => {
    const navigate = async (pathname: string) => {
      const route = await resolveRoute(pathname);
      Route = route.component;
      title = route.title;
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
