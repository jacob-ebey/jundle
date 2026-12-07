import { createSSRApp, type Component } from "vue";
import { renderToString } from "vue/server-renderer";

import Document from "./components/document.vue";

export async function renderPage(page: Component, title: string): Promise<Response> {
  const nonce = crypto.randomUUID();
  const app = createSSRApp(Document, { page, title, nonce });
  const html = await renderToString(app);
  return new Response(`<!doctype html>${html}`, {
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
