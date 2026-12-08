"use server-entry";

import { assetTags, withAssets } from "@jundle/svelte/server";
import * as svelteServer from "svelte/server";

import App from "./App.svelte";
import { resolveRoute } from "./router.ts";

// The client entry and global styles: the Svelte plugin
// auto-injects the assets this server-entry reaches
// (scripts, preloads, and styles) into the render.
import "./browser.ts";
import "./styles.css";

export async function render(url: string): Promise<Response> {
  const { title, component } = await resolveRoute(url);
  const nonce = crypto.randomUUID();
  // App is the hydration root on both sides: the client
  // hydrates App into #app, so the server renders App
  // directly into #app. Rendering a document component
  // around App would leave that component's anchor comment
  // inside #app, which App's hydration does not expect
  // (hydration_mismatch). The shell is therefore a string.
  const { result, assets } = await withAssets(async () =>
    svelteServer.render(App, { props: { component } }),
  );
  const html =
    `<!doctype html><html lang="en"><head><meta charset="utf8">` +
    `<meta name="viewport" content="width=device-width, initial-scale=1.0">` +
    `<title>${escapeHtml(title)}</title>${result.head}${assetTags(assets, nonce)}</head>` +
    `<body><div id="app">${result.body}</div></body></html>`;
  return new Response(html, {
    headers: {
      "content-type": "text/html; charset=utf-8",
      "content-security-policy": cspHeader(nonce),
    },
  });
}

function escapeHtml(text: string): string {
  return text
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;");
}

export function cspHeader(nonce: string): string {
  return [
    `script-src 'self' 'nonce-${nonce}'${import.meta.env.DEV ? " 'unsafe-eval'" : ""}`,
    `style-src 'self' 'nonce-${nonce}' https://fonts.googleapis.com`,
    `font-src 'self' https://fonts.gstatic.com`,
  ].join(";");
}
