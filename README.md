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
