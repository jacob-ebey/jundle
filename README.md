# jundle-zig

Spike: port the jundle bundler to Zig, using yuku as a Zig library
(parser + semantic + codegen in-process, no serialization boundary).

The bundler core compiles to WebAssembly. The JS host provides
exactly three bindings:

- `loadFile(path) -> source`
- `writeFile(path, contents)`
- `runPluginHooks(hook, payload) -> result`
