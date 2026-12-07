import { createSSRApp, type Component } from "vue";
import { renderToString } from "vue/server-renderer";

// Asset URLs for the built client entry and stylesheet. The
// url imports emit both into the client bundle and evaluate
// to their fingerprinted paths, so no manifest lookup is
// needed at runtime.
import browserUrl from "./browser.ts" with { type: "url" };
import stylesUrl from "./styles.css" with { type: "url" };

export async function renderPage(page: Component, title: string): Promise<Response> {
  const nonce = crypto.randomUUID();
  const app = createSSRApp(page);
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
