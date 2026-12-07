"use server-entry";

import { assetTags, withAssets } from "@jundle/svelte/server";
import * as svelteServer from "svelte/server";

import Document from "./components/document.svelte";
import { resolveRoute } from "./router.ts";

// The client entry and global styles: the Svelte plugin
// auto-injects the assets this server-entry reaches
// (scripts, preloads, and styles) into the render.
import "./browser.ts";
import "./styles.css";

export async function renderPage(url: string): Promise<Response> {
  const { title, component } = await resolveRoute(url);
  const nonce = crypto.randomUUID();
  // The document shell is a Svelte component; assets inject
  // into its head before any content.
  const { result, assets } = await withAssets(async () =>
    svelteServer.render(Document, { props: { title, component } }),
  );
  const html =
    "<!doctype html>" +
    result.body.replace("</head>", `${assetTags(assets, nonce)}</head>`);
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
  ].join("; ");
}
