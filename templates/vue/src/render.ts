import { createMemoryHistory } from "vue-router";
import { renderToString } from "vue/server-renderer";

import { createApp } from "./main.ts";

// Asset URLs for the built client entry and stylesheet. The
// url imports emit both into the client bundle and evaluate
// to their fingerprinted paths, so no manifest lookup is
// needed at runtime.
import browserUrl from "./browser.ts" with { type: "url" };
import stylesUrl from "./styles.css" with { type: "url" };

export async function render(url: string): Promise<Response> {
  const { app, router } = createApp(createMemoryHistory());
  await router.push(url);
  await router.isReady();

  const nonce = crypto.randomUUID();
  const title = (router.currentRoute.value.meta.title as string) ?? "Jundle Template";
  const body = await renderToString(app);
  const html =
    `<!doctype html><html lang="en"><head>` +
    `<meta charset="utf8">` +
    `<meta name="viewport" content="width=device-width, initial-scale=1.0">` +
    `<title>${title}</title>` +
    `<link rel="stylesheet" href="${stylesUrl}" nonce="${nonce}">` +
    `</head><body><div id="app">${body}</div>` +
    `<script type="module" src="${browserUrl}" nonce="${nonce}"></script>` +
    `</body></html>`;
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
