"use server-entry";

import { streamingIifeCode } from "@unhead/vue/stream/iife";
import { createStreamableHead } from "@unhead/vue/stream/server";
import { createMemoryHistory } from "vue-router";
import { renderToWebStream } from "vue/server-renderer";

import { createApp } from "./main.ts";

// The client entry and global styles as asset data: both
// become roots in the browser bundle, and these imports
// evaluate to their scripts/preloads/styles (dev module
// URLs in development, fingerprinted chunks in production).
import client from "./browser.ts" with { type: "assets" };
import styles from "./styles.css" with { type: "assets" };

const template =
  "<!doctype html><html><head></head>" + '<body><div id="app"><!--app-html--></div></body></html>';

export async function render(url: string): Promise<Response> {
  const { app, router } = createApp(createMemoryHistory());
  const nonce = crypto.randomUUID();
  const { head, wrapStream } = createStreamableHead({ nonce });
  app.use(head);
  // wrapStream only emits the window.__unhead__ queue stub;
  // the streaming client that drains it and populates
  // _head is normally injected by unhead's Vite plugin.
  // Without it, inject the IIFE ourselves (its inline
  // mode), before the client module runs.
  head.push({
    script: [{ innerHTML: streamingIifeCode, nonce, tagPriority: "critical" }],
  });
  // Feed the entry assets to unhead; it renders them into
  // the document head (styles before content, no FOUC) and
  // the client head instance adopts them on hydration.
  head.push({
    link: [
      ...styles.styles.map(({ href }) => ({ rel: "stylesheet" as const, href, nonce })),
      ...client.styles.map(({ href }) => ({ rel: "stylesheet" as const, href, nonce })),
      ...client.preloads.map(({ href }) => ({ rel: "modulepreload" as const, href, nonce })),
    ],
    script: client.scripts.map(({ src }) => ({ src, type: "module" as const, nonce })),
  });
  await router.push(url);
  await router.isReady();

  const stream = wrapStream(renderToWebStream(app), template);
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
