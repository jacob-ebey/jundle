# @jundle/cloudflare

Cloudflare Workers runner plugin for jundle: explicit runners, one
Miniflare instance per dev generation containing every configured
bundle's Worker, modules served shallowly on request (no dependency
pre-bundling).

```ts
import { cloudflareRunner } from "@jundle/cloudflare";
import { defineConfig } from "jundle";

export default defineConfig({
  clientBundle: "browser",
  serverBundle: "worker",
  bundles: {
    browser: { platform: "browser", entries: ["./src/client.ts"] },
    worker: {},
  },
  plugins: [cloudflareRunner({ bundles: { worker: true } })],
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

In dev the workerd inspector is on port 9229 by default
(`inspector: { port }` to move it, `inspector: false` to disable);
a proxy follows the current generation across edits, and `/__debug`
on the dev server links to DevTools. `tunnel: true` starts a Quick
Tunnel, `tunnel: "name"` a named tunnel, using the `cloudflared`
binary from `$CLOUDFLARED_PATH` or `PATH`.

workerd forbids `eval` in production, which some development
builds rely on. `unsafeEvalBinding: "__JUNDLE_UNSAFE_EVAL_BINDING__"`
(runner-level, or per bundle; `false` opts a bundle out) exposes
Miniflare's unsafe-eval function as that global in dev and
preview, and in development mode the plugin defines `eval` as
that identifier in the bundle, binding it from `env` in modules
that reference it. Production builds keep the native
`eval` and never reference the binding.

## Build, preview, deploy

`build()` writes a generated `wrangler.json` into each cloudflare
bundle's output directory; the input Wrangler config is never
mutated. The generated config's `main` points at the built entry
chunk and `assets.directory` at the client bundle's output
(`assetsBundle` overrides, `assetsBundle: false` keeps the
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
directory under custom config names deploy via `deployCloudflare`
or `wrangler deploy -c <output wrangler.json>`. Add `.wrangler` to
`.gitignore`.

```ts
import { build } from "jundle";
import { deployCloudflare, previewCloudflare } from "@jundle/cloudflare";

import config from "./jundle.config.ts";

await build(config);
const preview = await previewCloudflare(config); // built output in Miniflare
await deployCloudflare(config); // wrangler deploy, dependencies first
```
