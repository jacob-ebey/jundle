# jundle-zig

The jundle bundler core in Zig, using yuku as a library (parser +
semantic + codegen in-process, no serialization boundary).

The core is a native Zig binary. The JS host (`packages/jundle`)
spawns it and services `loadFile` / `writeFile` /
`runPluginHooks` over length-prefixed stdio frames
(`src/host.zig`). Config crosses once as JSON, including the
canonical project root; manifest JSON crosses back.

Module resolution is native (`src/resolver.zig`): relative and
absolute paths, `node_modules` walk, package.json
`exports`/`imports` with conditions and subpath patterns,
mainFields, extension probing, directory index, symlink
canonicalization, and module-type detection. Plugin `resolve`
hooks take precedence over native resolution.

Distribution is esbuild/rollup-style: per-target packages
`@jundle/darwin-arm64`, `@jundle/darwin-x64`, `@jundle/linux-x64`,
`@jundle/linux-arm64`, `@jundle/win32-x64` with `os`/`cpu` fields,
listed as `optionalDependencies` of `jundle`, so installers
download only the matching binary.

Tailwind CSS v4 is supported through the `@jundle/tailwindcss`
plugin package (`packages/jundle-tailwindcss`): add
`tailwindcss()` to `plugins` and `@import "tailwindcss"` in a
stylesheet; utility candidates are scanned from the project
root (honoring `@source`), and the generated CSS goes through
the normal CSS asset pipeline.

Build: `pnpm run build` (host target + recursive tsc).
Test: `pnpm test`.
Profile: `pnpm run profile`.
Cross-compile all targets: `pnpm run build:all-targets`.
