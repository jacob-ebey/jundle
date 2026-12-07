"use server-entry";

import { assetTags, withAssets } from "@jundle/vue/server";
import { createMemoryHistory } from "vue-router";
import { renderToString } from "vue/server-renderer";

import { createApp } from "./main.ts";

// The client entry and global styles: the Vue plugin
// auto-injects the assets this server-entry reaches
// (scripts, preloads, and styles) into the render.
import "./browser.ts";
import "./styles.css";

export async function render(url: string): Promise<Response> {
  const { app, router } = createApp(createMemoryHistory());
  await router.push(url);
  await router.isReady();

  const nonce = crypto.randomUUID();
  const title = (router.currentRoute.value.meta.title as string) ?? "Jundle Template";
  const { result: body, assets } = await withAssets(() => renderToString(app));
  const html =
    `<!doctype html><html lang="en"><head>` +
    `<meta charset="utf8">` +
    `<meta name="viewport" content="width=device-width, initial-scale=1.0">` +
    `<title>${title}</title>` +
    // Assets before content: no flash of unstyled content.
    assetTags(assets, nonce) +
    `</head><body><div id="app">${body}</div></body></html>`;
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
