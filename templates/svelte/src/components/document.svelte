<script lang="ts">
  import type { Component } from "svelte";

  import App from "../App.svelte";

  let { title, component }: { title: string; component: Component } = $props();
</script>

<html lang="en">
  <head>
    <meta charset="utf8" />
    <meta name="viewport" content="width=device-width, initial-scale=1.0" />
    <title>{title}</title>
  </head>
  <body>
    <div id="app"><App {component} /></div>
  </body>
</html>
