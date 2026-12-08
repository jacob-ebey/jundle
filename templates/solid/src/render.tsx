"use server-entry";

import { assetTags, lazyAssetManifest, withAssets } from "@jundle/solid/server";
import { renderToStream } from "@solidjs/web";

import Document from "./components/document.tsx";
import { Router, titleFor } from "./router.ts";

// The client entry and global styles: the Solid plugin
// auto-injects the assets this server-entry reaches
// (scripts, preloads, and styles) into the render.
import "./browser.tsx";
import "./styles.css";

export async function render(url: string): Promise<Response> {
  const nonce = crypto.randomUUID();
  // The document shell is a Solid component; assets inject
  // into its head before any content.
  const { result, assets } = await withAssets(
    async () =>
      await renderToStream(
        () => (
          <Document title={titleFor(url)} nonce={nonce}>
            <Router url={url}>{(props) => <>{props.children}</>}</Router>
          </Document>
        ),
        // The Solid plugin injects each lazy route module's
        // $$moduleUrl (its client chunk / dev module URL);
        // lazyAssetManifest resolves it so Solid preloads
        // the route for hydration.
        { nonce, manifest: lazyAssetManifest },
      ),
  );
  const html = "<!doctype html>" + result.replace("</head>", `${assetTags(assets, nonce)}</head>`);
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
