"use server-entry";

import "@angular/compiler";
import { assetTags, withAssets } from "@jundle/angular/server";
import { CSP_NONCE, enableProdMode, provideZonelessChangeDetection } from "@angular/core";
import { bootstrapApplication } from "@angular/platform-browser";
import { provideServerRendering, renderApplication } from "@angular/platform-server";
import { provideRouter } from "@angular/router";

import { App, routes } from "./app.ts";

// The client entry and global styles: the Angular plugin
// auto-injects the assets this server-entry reaches
// (scripts, preloads, and styles) into the render.
import "./browser.ts";
import "./styles.css";

if (import.meta.env.PROD) enableProdMode();

export async function render(url: string): Promise<Response> {
  const nonce = crypto.randomUUID();
  const { result, assets } = await withAssets(() =>
    renderApplication(
      (context) =>
        bootstrapApplication(
          App,
          {
            providers: [
              provideZonelessChangeDetection(),
              provideRouter(routes),
              provideServerRendering(),
              { provide: CSP_NONCE, useValue: nonce },
            ],
          },
          context,
        ),
      {
        document:
          '<!doctype html><html lang="en"><head><meta charset="utf8" />' +
          '<meta name="viewport" content="width=device-width, initial-scale=1.0" />' +
          "<title>Jundle Template</title></head>" +
          "<body><app-root></app-root></body></html>",
        url,
      },
    ),
  );
  // Assets inject into the head before any content.
  const html = result.replace("</head>", `${assetTags(assets, nonce)}</head>`);
  return new Response(html, {
    headers: {
      "content-type": "text/html; charset=utf-8",
      "content-security-policy": cspHeader(nonce),
    },
  });
}

export function cspHeader(nonce: string): string {
  return [
    // Angular JIT compiles templates with the Function
    // constructor, so script-src needs 'unsafe-eval'.
    `script-src 'self' 'nonce-${nonce}' 'unsafe-eval'`,
    `style-src 'self' 'nonce-${nonce}' https://fonts.googleapis.com`,
    `font-src 'self' https://fonts.gstatic.com`,
  ].join("; ");
}
