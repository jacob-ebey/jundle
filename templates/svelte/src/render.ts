"use server-entry";

import { createHead, transformHtmlTemplate, UnheadContextKey } from "@unhead/svelte/server";
import * as svelteServer from "svelte/server";

import App from "./App.svelte";
import { resolveRoute } from "./router.ts";

// The client entry and global styles as asset data: both
// become roots in the browser bundle, and these imports
// evaluate to their scripts/preloads/styles (dev module
// URLs in development, fingerprinted chunks in production).
import client from "./browser.ts" with { type: "assets" };
import styles from "./styles.css" with { type: "assets" };

export async function render(url: string): Promise<Response> {
  const { title, component } = await resolveRoute(url);
  const nonce = crypto.randomUUID();
  const head = createHead();
  // Feed the entry assets to unhead; it renders them into
  // the document head (styles before content, no FOUC).
  head.push({
    link: [
      ...styles.styles.map(({ href }) => ({ rel: "stylesheet" as const, href, nonce })),
      ...client.styles.map(({ href }) => ({ rel: "stylesheet" as const, href, nonce })),
      ...client.preloads.map(({ href }) => ({ rel: "modulepreload" as const, href, nonce })),
    ],
    script: client.scripts.map(({ src }) => ({ src, type: "module" as const, nonce })),
  });
  const context = new Map([[UnheadContextKey, head]]);
  // App is the hydration root on both sides: the client
  // hydrates App into #app, so the server renders App
  // directly into #app. Rendering a document component
  // around App would leave that component's anchor comment
  // inside #app, which App's hydration does not expect
  // (hydration_mismatch). The shell is therefore a string,
  // with unhead filling its head.
  const result = await svelteServer.render(App, {
    props: { component, title },
    context,
  });
  const html = transformHtmlTemplate(
    head,
    `<!doctype html><html><head>${result.head}</head>` +
      `<body><div id="app">${result.body}</div></body></html>`,
  );
  return new Response(html, {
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
  ].join(";");
}
