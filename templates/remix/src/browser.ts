"use client-entry";

import { run } from "remix/component";

const app = run({
  async loadModule(moduleUrl, exportName) {
    const mod = await import(/* @vite-ignore */ moduleUrl);
    const Component = mod[exportName];
    if (typeof Component !== "function") {
      throw new Error(`Unknown component: ${moduleUrl}#${exportName}`);
    }
    return Component;
  },
});

app.addEventListener("error", (event) => {
  console.error(event.error);
});
