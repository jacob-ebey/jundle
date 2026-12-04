# jundle-zig

Spike: port the jundle bundler to Zig, using yuku as a Zig library
(parser + semantic + codegen in-process, no serialization boundary).

The bundler core compiles to WebAssembly. The JS host provides
exactly three bindings:

- `loadFile(path) -> source`
- `writeFile(path, contents)`
- `runPluginHooks(hook, payload) -> result`

## Spike status (2026-12-03)

Working end to end: Zig core (wasm32-freestanding) links yuku's
`parser` module as a library dependency (`../yuku` path dep),
DFS-loads relative ESM imports through the host `loadFile`
binding, runs a `transform` plugin hook through
`runPluginHooks`, strips import/export syntax on the yuku AST,
prints with yuku codegen in dependency order, and writes via
`writeFile`. Fixture bundles and runs (`hello jundle-zig v1.0.0`,
with the plugin replacing `__VERSION__`).

Not yet ported: resolution (bare specifiers, conditions,
environments), multiple bundles/contexts, CJS conversion,
tree-shaking, chunking, renaming/deconfliction, source maps,
RSC transforms. Those are the real port; this proves the
host-binding shape and the yuku-as-library integration.

## Resolver bindings (2026-12-03)

Host bindings now: `loadFile`, `writeFile`, `runPluginHooks`,
`createResolver(optionsJson) -> id`, and
`resolve(id, specifier, importer) -> path`. The host maps these
to oxc-resolver (`ResolverFactory` per id, sync resolve); options
cross once as JSON, each resolve crosses as two short strings and
returns one path string. All graph/transform/emit work stays in
Zig. Bare specifiers work (fixture imports `greeter` from
node_modules exports).

## Workspace + fixture (2026-12-03)

Reworked to a pnpm workspace (`packages/jundle`,
`packages/react-server-dom-jundle`, `fixture`) with the fixture
moved from jundle-js. `packages/jundle` exposes the same public
`build(config)` API shape and plugin entry points
(`jundle/plugins/cjs-to-esm`, `jundle/plugins/react`).

The fixture compiles through the Zig core to
`fixture/dist/node/server.js` but does not run yet. Known gaps,
in the order they bite:

1. No TypeScript type erasure (yuku codegen prints types; jundle
   erases in a walk) — output contains `type` declarations.
2. `react-server-dom-webpack` not yet a dependency of the RSD
   package; `jundle:ssr-manifest` / `jundle:server-functions-manifest`
   virtual modules not implemented.
3. No bundle/environment/context graph semantics yet (single
   graph per entry), no CJS conversion, no JSX transform, no
   tree-shaking/chunking/renaming, no RSC transforms.

## Native binaries (2026-12-03)

The core is a native Zig binary, not wasm. The JS host spawns it
and services loadFile/writeFile/runPluginHooks/createResolver/
resolve over length-prefixed stdio frames (src/host.zig).

Distribution is esbuild/rollup-style: per-target packages
`@jundle/darwin-arm64`, `@jundle/darwin-x64`, `@jundle/linux-x64`,
`@jundle/linux-arm64`, `@jundle/win32-x64` with `os`/`cpu` fields,
listed as `optionalDependencies` of `jundle`, so installers
download only the matching binary. The loader resolves
`@jundle/<platform>-<arch>/jundle`, falling back to a local
`packages/jundle/zig-out/bin/jundle` dev build.

Build: `pnpm run build` (host target + recursive tsc).
Cross-compile all targets: `pnpm run build:all-targets`.
