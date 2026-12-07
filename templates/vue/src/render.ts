"use server-entry";

import { createAssetsTransformStream } from "@jundle/vue/server";
import { createMemoryHistory } from "vue-router";
import { renderToWebStream } from "vue/server-renderer";

import Document from "./components/document.vue";
import { createApp } from "./main.ts";

// The client entry and global styles: the Vue plugin
// auto-injects the assets this server-entry reaches
// (scripts, preloads, and styles) into the render.
import "./browser.ts";
import "./styles.css";

export async function render(url: string): Promise<Response> {
  const { app, router } = createApp(createMemoryHistory(), Document);
  await router.push(url);
  await router.isReady();

  const nonce = crypto.randomUUID();
  // The document shell is a Vue component; assets inject
  // into its head, or above the next content chunk once the
  // head has been emitted.
  const stream = renderToWebStream(app).pipeThrough(
    createAssetsTransformStream({ nonce }),
  );
  return new Response(stream, {
    headers: {
      "content-type": "text/html; charset=utf-8",
      "content-security-policy": cspHeader(nonce),
    },
  });
}

export function cspHeader(nonce: string): string {
  return [
    `script-src 'self' 'nonce-${nonce}'${import.meta.env.DEV ? " 'unsafe-eval'" : ""}`,
    `style-src 'self' 'nonce-${nonce}' https://fonts.googleapis.com`,
    `font-src 'self' https://fonts.gstatic.com`,
  ].join("; ");
}
