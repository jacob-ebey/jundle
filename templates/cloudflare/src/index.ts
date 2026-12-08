// Cross-bundle entry assets: the client entry and global
// styles become roots in the browser bundle (the default
// clientBundle), and these imports evaluate to their asset
// data — dev module/style URLs in development, fingerprinted
// Workers Assets paths (plus preloads) in production. Asset
// URLs are never hard-coded: they are not consistent
// between dev and prod.
import client from "./client.ts" with { type: "assets" };
import styles from "./styles.css" with { type: "assets" };

function assetTags(): string {
  return [
    ...styles.styles.map(({ href }) => `<link rel="stylesheet" href="${href}">`),
    ...client.styles.map(({ href }) => `<link rel="stylesheet" href="${href}">`),
    ...client.preloads.map(({ href }) => `<link rel="modulepreload" href="${href}">`),
    ...client.scripts.map(({ src }) => `<script type="module" src="${src}"></script>`),
  ].join("");
}

export default {
  fetch(request: Request): Response {
    const url = new URL(request.url);
    if (import.meta.env.DEV) {
      if (url.pathname === "/.well-known/appspecific/com.chrome.devtools.json") {
        return Response.json({
          root: typeof process !== "undefined" && process.cwd ? process.cwd() : "/",
          uuid: crypto.randomUUID(),
        });
      }
    }
    if (url.pathname === "/api/hello") {
      return Response.json({ hello: "from the worker" });
    }
    return new Response(`<!doctype html><head>${assetTags()}</head><div id="app"></div>`, {
      headers: { "content-type": "text/html" },
    });
  },
};
