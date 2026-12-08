# @jundle/cloudflare

Cloudflare Workers runner plugin for jundle: explicit runners, one
Miniflare instance per dev generation containing every configured
bundle's Worker, modules served shallowly on request (no dependency
pre-bundling).

```ts
import { cloudflare } from "@jundle/cloudflare";
import { defineConfig } from "jundle";

export default defineConfig({
  clientBundle: "browser",
  serverBundle: "worker",
  bundles: {
    browser: { platform: "browser", entries: ["./src/client.ts"] },
    worker: {},
  },
  plugins: [cloudflare({ bundles: { worker: true } })],
  configureServer(server) {
    return () => {
      server.use((request) => server.runners.worker.fetch("./src/index.ts", request));
    };
  },
});
```

Each bundle reads its own Wrangler config (`wrangler.jsonc` by
default, or `configPath`), including bindings, assets, triggers, and
named environments. Assets-only Workers (assets, no `main`) are
supported. The runner also exposes `scheduled()`, `email()`, and
`connect()` dispatch for handlers with no HTTP surface.

The Wrangler config only declares the assets binding; the plugin
supplies the directory (the client bundle's output, `assetsBundle`
overrides):

```jsonc
{
  "name": "my-worker",
  "main": "src/index.ts",
  "compatibility_date": "2026-01-01",
  "compatibility_flags": ["nodejs_compat"],
  "assets": { "binding": "ASSETS" },
}
```

A config `main` is added to the bundle's entries if absent.
`nodejs_compat` makes the bundle platform `"node"` unless the
bundle sets a platform explicitly.

In dev the workerd inspector is on port 9229 by default
(`inspector: { port }` to move it, `inspector: false` to disable);
a proxy follows the current generation across edits, and `/__debug`
on the dev server links to DevTools. `tunnel: true` starts a Quick
Tunnel, `tunnel: "name"` a named tunnel, using the `cloudflared`
binary from `$CLOUDFLARED_PATH` or `PATH`.

workerd forbids `eval` in production, which some development
builds rely on. `unsafeEvalBinding: "__JUNDLE_UNSAFE_EVAL_BINDING__"`
(runner-level, or per bundle; `false` opts a bundle out) exposes
Miniflare's unsafe-eval function as that global in dev,
and in development mode the plugin defines `eval` as
that identifier in the bundle, binding it from `env` in modules
that reference it. Production builds keep the native
`eval` and never reference the binding.

## Build and deploy

`build()` writes a generated `wrangler.json` into each cloudflare
bundle's output directory; the input Wrangler config is never
mutated. The generated config's `main` points at the built entry
chunk and `assets.directory` at the client bundle's output
(`assetsBundle` overrides, `assetsBundle: false` keeps a
configured directory). `upload_source_maps` is preserved and forces
source-map emission. A named environment is flattened into the
generated config (environment values merged, Worker name suffixed),
so it is used as-is with no `--env`. The build also writes
`.wrangler/deploy/config.json` beside the input Wrangler config —
the redirect Wrangler defines for generated configs — so plain
`wrangler dev` and `wrangler deploy` after a build run against the
compiled output with no `-c` flag, as with the official Vite
plugin. There is one redirect per config directory, for the bundle
whose config Wrangler discovers there; auxiliary bundles sharing a
directory under custom config names deploy via
`wrangler deploy -c <output wrangler.json>`. Add `.wrangler` to
`.gitignore`.
