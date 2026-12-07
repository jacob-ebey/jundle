# jundle Zig porting spec

Precise specification of jundle-js behavior for the Zig implementation,
derived from `graph-builder.ts`, `unified-graph.ts`, `chunk.ts`,
`tree-shake.ts`, `emit.ts`, `plugins/react.ts`, `reference-id.ts`,
`source-map.ts`, `strip-types.ts`, `define.ts`, `types.ts`, `config.ts`,
`context.ts`, `mod.ts` in jundle-js `packages/jundle/src/`.
Questionable decisions are called out in §10 instead of being specified
blindly.

## 0. Pipeline and config

`build(config)` order: resolveConfig → createContext → graph build
(entries added concurrently, then `done()`) → tree-shake (if enabled,
default on) → chunk → emit. Returns `{graph, chunks, manifest}`.

Config resolution:

- Plugins filtered to non-null objects; each plugin's `config` hook runs
  in order, result replaces config if truthy.
- `root` defaults to cwd. `clientBundle` default `"browser"`,
  `serverBundle` default `"node"`.
- Platform per bundle: explicit, else bundle name `browser`→browser,
  `cloudflare`→cloudflare, `node`→node, else neutral.
- Root `mode`: `"development"` or `"production"` (default
  `"production"`; CLI `--mode` overrides the config value).
- Define per bundle: `{"process.env.NODE_ENV": "\"<mode>\"", ...bundle.define}`
  on **all** platforms.
- Minify per bundle: `bundle.minify ?? (mode == "production")`.
  Codegen prints `pretty` in development mode, `compact` otherwise.
- Source maps per bundle: `bundle.sourceMaps ?? output.sourceMaps ??
  (mode == "development" || platform != "browser")`.
- `outDir` per bundle resolved against root; output dir default `dist`.
- Treeshake: `false` disables; object enables with optional
  `moduleSideEffects`; otherwise enabled.

Resolution context (per bundle root + per environment):

- Default conditions: node `["node","import","default"]`, cloudflare
  `["workerd","import","default"]`, else `["import","default"]`.
  A `"..."` condition expands to the platform defaults in place.
- Default externals: node builtins (both bare and `node:` forms) for
  node; cloudflare list + node builtins for cloudflare; none otherwise.
  `"..."` in externals expands likewise. Externals sorted; a package
  external covers subpaths (`yuku` covers `yuku/utils`, not `yuku-utils`);
  RegExp externals test the request.
- Resolvers deduplicated by JSON of (conditions, externals). Resolver =
  oxc-resolver `ResolverFactory({conditionNames, moduleType:true, tsconfig:"auto"})`,
  cached per (request, importer, sorted attributes). (Superseded:
  resolution is now native in `src/resolver.zig`, matching these
  semantics; see its header for deviations.)
- Resolve order: externals → manifest virtual specifiers
  (`jundle:ssr-manifest`, `jundle:server-functions-manifest`, unless
  externalized) → plugin `resolve` hooks → native resolver from importer
  dir (or root). Failure throws `Failed to resolve "<req>" from "<importer>". <err>`.
- Module type: resolver's if given, else `.cjs/.cts`→commonjs,
  `.mjs/.mts`→module, `.js/.jsx`→nearest package.json `type`
  (absent→commonjs), else module.
- Load: manifest specifiers return placeholder
  `export default {};\nexport const referenceExports = {};\n`;
  plugin `load` hooks in order; else read file (utf8; bytes for
  addon/wasm). Load cached by id for the build.
- `contextFor(bundle, env)`: env's context if defined, else bundle
  resolution context, else undefined.

Entry handling: resolve each entry with its bundle/environment resolver;
external entry is an error; `addEntry` after load completes.

## 1. Module identity and unified graph

Identity = `(bundle, environment, file)`; externals `(null, null, request)`,
one node per request shared across bundles. Canonical key `keyOf`:
external `external:<file>`; with env `<bundle>:<env>::<file>`; else
`<bundle>::<file>`. Canonical strings are map keys, rewritten into AST
specifiers, and accepted again as import specifiers (graph-ID fast path).
`parseKey`: `external:` prefix (non-empty remainder); else first `::`
splits head/file, head must not contain `/`, head splits on `:` into
1 part (bundle) or 2 (bundle, env), both non-empty; file non-empty.

Node kinds: `module` {moduleType (always "module" stored), content AST,
imports, exports, client bool, splitPoint, referenceTarget},
`external` {request}, `client-entry` {target}, `server-entry` {target}.
Note: `server-entry` node kind (bare reference) ≠ bundle `serverEntries`
set (`"use server-entry"` markers); `client-entry` node ≠ bundle entry.

ImportRef {target, kind static|dynamic, specifier as written,
bindings[{imported, local, typeOnly}], phase source|defer|null} — one
per declaration/call/re-export record, duplicates retained.
ExportRef {kind named|reExport|namespace|star|equals|global, name?,
local?, from?, fromName?, specifier?, typeOnly}.

Graph storage, all insertion-ordered (observable): nodes, dependents
reverse index split static/dynamic (entries may pre-exist target),
bundles {entries, serverEntries} deduplicated by canonical key,
clientEntryImports (importer → deduped reference keys for erased
side-effect client-entry imports).

Operations: addBundle idempotent; addEntry/addServerEntry auto-create
bundle; addModule replaces at same key preserving position, links
initial imports, does NOT unlink replaced node's imports (use
setImports); removeModule unlinks outgoing, removes incoming refs,
deletes from entries/serverEntries, deletes node+dependents (not
clientEntryImports); markSplitPoint/markReference throw on
unknown/non-module (`Unknown module: <id>`, `Module <id> is not a module node`);
setImports unlinks all old then links all new; addImport requires
existing module source and existing target, appends duplicates;
removeImport removes all matching (target,kind); dependenciesOf dedupes
by first occurrence; dependentsOf static-then-dynamic deduped;
transitive queries are iterative DFS LIFO (stack, neighbors pushed in
adjacency order, includeSelf appended at end unless cycle-seen);
topologicalSort/findCycle iterative DFS, dependency-first order,
closed cycle path, CycleError `Cycle detected: a -> b -> a` (builder
itself never throws it). toJSON shape as in unified-graph.ts (bundles
in insertion order, externals separate, module content printed,
client/splitPoint/referenceTarget/phase omitted unless set).

`followReference(id)`: follow client-entry/server-entry target chain;
missing/module/external returns input; does NOT follow referenceTarget;
no cycle guard.

`resolveExport(key, name)`: seen-set key `<key>#<name>`, chain appended
before node check; copies of seen/chain per branch. Direct export =
first non-typeOnly with matching name. reExport with from+fromName →
followReference, external returns as-is, else recurse. Else local
binding that is a static import (non-typeOnly, imported != "*") →
recurse into target (external: synthesized reExport ref). Else return
self. No direct: star re-exports in order (never for "default"),
first internal success wins, first external star remembered as
fallback. Ambiguous stars not detected. Type-only invisible.

## 2. Graph builder

State: abort controller, in-progress task set, cache canonical →
in-flight build (inserted before awaiting; failures stay cached;
first caller's moduleType/chain wins).

`loadAndTransform(bundle, env, id, moduleType, chain)`: if key in
chain ancestors → return key immediately (cycle back-edge, edge still
recorded by caller; ESM cycles legal). Else cached/shared build.

Load order per module:

1. context.load.
2. Parse module/commonjs content (analyze, module, no parens, no
   semantic errors); AST content passes through.
3. Define fold (bundle define, before plugins) if non-empty;
   dirty = changed.
4. Plugin transform pipeline in order; AST result sets dirty, text
   result parsed immediately; next plugin sees SourceFile.
5. Final moduleType must be "module" else throw
   `Module type <t> not supported for <id>` (CJS plugin must convert).
6. buildParsedModule.

buildParsedModule: JSX transform (tsx/jsx only, automatic runtime,
import source "react") and namespace re-export desugar
(`export * as ns from "m"` → `import * as ns from "m"; export {ns};`,
generated local `__jundle_ns_export_<n>` for non-identifier exported,
skips type-only) — both always run, dirty ORed.

Directive scan (top-level, sequential, first routing directive wins):

- `"use client-entry"`: non-client bundle → load in client bundle
  (env undefined), addEntry there, install client-entry reference node
  here, return. Client bundle → strip, continue.
- `"use server-entry"`: client bundle → throw
  `Server module <id> imported in client bundle.`; else
  addServerEntry(bundle, key), strip, continue. Marker only.
- `"use client"`/`"use server"`: routeCrossContext; if routed return;
  else set isClient/isServer, strip, continue. Non-routing directives
  kept.

routeCrossContext: targetContext = contextFor(canonical bundle root)
(client bundle for client, server bundle for server); if undefined or
equals current context → no route (flag only). Else findTargetGraph:
current bundle root if context matches → current bundle environments
in insertion order → canonical bundle root → throw
`No graph with context "<ctx>" for a "<directive>" module: ...`.
Load split point there, markSplitPoint. Canonical copy: if canonical
root context matches and target isn't canonical root, also load +
markSplitPoint there (client asset / server copy). Hook args
{id, target: depKey, exports: real node's exports or [], fromContext,
toContext, bundleName}; first non-null plugin hook wins
(transformClientModuleForServerGraph / transformServerModuleForClientGraph).
Result must be module type; parse; dirty = isAst || jsx || desugar
(short-circuit quirk, §10); reanalyze if dirty; linkModule as normal
module with client=false, no directive scan/define/transform pipeline
on generated code; markReference(key, depKey). No hook → bare
client-entry/server-entry reference node. No entry added for split points.

In-place `"use server"`: if isServer and not yet transformed and
current context == server context: reanalyze if dirty, first
transformServerModuleForServerGraph hook with {id, key,
content: file.source (original text!), exports[{name,kind,local,typeOnly}],
context, bundleName}; result recurses buildParsedModule with
serverTransformed=true (same key). No result → link normally.

linkModule: insert module node first (empty imports/exports, client
flag) for cycle back-edges. Group imports: declaration lookup by node
identity; skip augmentation records; snapshot records; group key =
declaration, else call node for dynamic/require, else throw
`Could not locate ImportDeclaration for import of "<spec>"`.
Fully type-only groups: no resolve/edge, declaration stripped.
Link import groups (concurrently in JS; sequential Zig changes node
insertion order only). Side-effect client-entry erasure (non-client
bundle only): static, bindingless, declaration present, target kind
client-entry → addClientEntryImport, strip declaration, drop edge.
Then linkExports. Refs = import refs ++ re-export refs. Strip
toRemove indices. setImports/setExports. No reanalyze after rewriting.

linkImport: kind dynamic if any record dynamic or phase defer, else
static (require = static). Attributes from declaration; effective env
= attributes.env || environment. Resolve+load via per-file cache
(key: bundle, env, importer, specifier, sorted attrs). Manifest
context gate after load (ssr-manifest: client or server context;
server-functions-manifest: server only; external bypasses; re-exports
not gated) with exact error strings in graph-builder.ts. Bindings
from records with local (namespace/importEquals → imported "*").
Rewrite AST specifier to keyOf(depKey) unless external (declaration
source or call literal). Ref keeps original specifier; phase from
first record.

linkExports: per semantic export record; non-typeOnly with specifier
→ resolve/load (shared cache), static bindingless ref per record
(duplicates retained), rewrite declaration source unless external.
Type-only re-exports recorded with from=null, no edge.

resolveAndLoad: graph-ID fast path if parseKey(specifier) exists in
graph (external → external; reference node → itself; module → load
that key; attributes/env ignored). Else resolver by env/bundle
(missing → `No resolver for bundle "<b>"[, environment "<e>"].`),
external → add external node, else loadAndTransform in importing
bundle with effective env. Cross-bundle movement only via routing,
client-entry, or graph IDs.

## 3. Tree-shaking

Analysis per module (lazy, cached): stmtRefs (root bindings referenced
per top-level statement, non-type refs), bindingStmts (root binding →
declaring top-level statements), importBinding (binding → ref, later
wins), import declaration matching (specifier or graph-ID match,
binding count = distinct specifier locals, locals subset), dynamic
import zip by specifier order, default export statement.
topLevelStatementOf: span binary search with parent-climb fallback
for zero-span/ambiguous.

Liveness: FIFO work queue; markModule/markExport/markAllExports follow
references, markStmt does not mark module. Seeds: bundle entries +
server entries (keepModules raw key, markModule, markAllExports),
then split-point modules likewise. Dynamic targets discovered during
processing.

processModule: mark every impure top-level statement; static
bindingless refs (side-effect + re-export edges) markModule target
(+ declaration statement). processExport: resolveExport, mark chain
hops, external re-export marks target export, namespace/star marks
all exports, defining binding's statements marked, export statements
marked. processAllExports: every named export (incl. type-only),
star/namespace → markAllExports(from). processStmt: referenced import
bindings mark target exports (namespace narrowing), local bindings
mark declaring statements, dynamic imports keep+mark target with
narrowing. `"use client"` split points seed the module live but NOT
all exports — they are not entry points. A live export of a generated
reference module propagates to every same-file split-point copy
(client bundle + SSR); a namespace-proxy export marks all. Facades
and manifest `referenceExports` carry only live exports (merged
client chunks union names per chunk id).

Narrowing: namespaceUsedExports — member-access only, else all;
computed string literal ok, write to binding escapes, `ns.foo=1` uses
foo. dynamicImportExports — await/paren unwrap; .then callback param
(identifier namespace or object pattern), member name, declarator/
assignment patterns, expression statement → none, else all.
patternExports: rest/computed/non-literal key → all.

Purity: import/export-all pure; export-named recurses; export-default
function/class/interface or pure expr; variable declarators pure
inits (pattern defaults ignored); function/class/empty pure (heritage
ignored); expression statement pure expr; else impure. Pure exprs:
literals, identifiers, this/super/meta, template/array/object/unary/
binary/logical/conditional/member (getters ignored), function/class
exprs, TS wrappers, sequence. Impure: calls, new, assign, update,
await, dynamic import, tagged template, yield, JSX, ChainExpression.

Module side-effect freedom (only for whole-module drop): config
boolean/function > first plugin hook non-null > nearest package.json
sideEffects (false → free; array → glob match; true falls through) >
AST purity of all statements. Package walk: first parsed package.json
stops even without field; errors continue upward; glob: strip `./`,
no-slash matches basename, `**` segment = `.*`, `*`=`[^/]*`,
`?`=`[^/]`, no negation/classes.

Drop: not live → drop; diagnostics → keep whole; live but no live
exports and side-effect-free → drop; keepModules exempt. Elimination
per statement kind (import binding filtering with isUsed/live-export
checks, export-named declaration keep/de-export/drop, export list
specifier filtering, export-all keep iff all-exports-live or target
live, export-default live/pure-drop/impure-expression-statement),
then append all dynamic refs, re-export edge preservation refs, global
export refs. No reanalyze after elimination.

## 4. Chunking

Client entry points first: per server entry, DFS stack over
dependencies (static+dynamic), reference targets, referenceTarget;
split-point modules associate themselves and same-file split-point
siblings with the server entry. clientEntries set = raw targets of
client-entry nodes (naming only).

Per bundle: modules = module-kind nodes of bundle. Roots = entries,
split points, dynamic targets (reference-followed). Server-entry
markers are NOT roots. `"use client"` split points with a non-empty
client-entry-point set merge into one root per server-entry signature
(chunk id `client-group:<sorted server entries>`, named `client-<hash>.js`),
in both the client bundle and SSR graphs; server actions, dynamic
targets, entries, and client components no server entry reaches keep
individual roots. Adjacency static only, reference-followed,
intra-bundle, duplicates/self-edges preserved, import order.
Kosaraju SCCs iterative, exact DFS orders (member order observable);
SCC list importers-first; static cycle = one SCC = one chunk.

Ownership walk per SCC in order: roots in SCC → chunk key = first
root, owner added; else one real owner → that chunk; zero real owners
→ unreachable chunk keyed by first SCC member; multiple → shared
chunk `shared:<sorted owners comma-joined>`. `client:<serverEntry>`
owners are associations, never real owners, never create chunks.
Root = ownership boundary (propagate only own key); non-root
propagates all owners (shared key itself not propagated); split-point
members add client: associations to propagation. Chunk metadata:
isEntry, isSplitPoint, clientEntryPoints (sorted in record).
Chunk modules in SCC-append order (importers first).

Chunk deps after all bundles: per chunk/module/ref order,
reference-followed target chunk, ordered static/dynamic sets,
cross-bundle included, externals/dropped skipped.

Chunk ID = chunk key (identity-based, no content hash). Names:
entry chunk `<stem>.js`, or `<stem>-<hash8>.js` if entry is a
client-entry target; shared `shared-<hash8>.js`; split/dynamic/
unreachable `<stem of first module>-<hash8>.js`; hash8 = first 8 hex
of SHA-256(chunk key). chunkFileNames override receives empty deps
and empty clientEntryPoints (quirk). Name disambiguation per bundle
with `-2`, `-3` before last dot.

## 5. Emission

Order: group chunks by bundle (first-appearance), moduleChunk map
(last wins), generate manifest virtual module bodies, assign names
for ALL chunks, compute facades, emit per bundle sequentially.
Out dir: bundle outDir else output.dir/bundle.

Per chunk: apply renames once, modules in reverse chunk order
(dependencies first), rewrite declarations, strip types + placeholder
replacement in one walk, print minified per module, join with `\n`,
append facade export, source-map comment/file per bundle setting
(false / inline base64 / external .map).

Relative chunk specifier: relative path between bundle out dirs,
`/` separators, `./` prefix unless starts with `.`. Rewritten string
literals get JSON.stringify raw.

Naming: claim(desired) → desired or desired$2, $3... Phases per chunk
in module order: (1) export bindings (desired = original name) +
expression defaults (`<sanitized basename>$default`); (2) import
bindings — same-chunk defining export's wide name aliased directly
(no claim), namespace/cross-chunk/external claim local name,
unresolvable same-chunk export throws; (3) remaining root bindings.
wideForModuleExport via resolveExport.

Rename application: batch direct identifier rename with validation
(duplicate final names unless import-only aliasing, collision with
non-pending root binding, eval/arguments strict, JSX lowercase tag,
shadow lookup, capture check; substring/`\u` optimization), else
per-binding fallback with temporary `__jundle_rename_<n>` moves.
Exact error strings in emit.ts.

Facades: map exportedName → wide binding | null (null = kept
re-export provides it). Internal cross-chunk imports export wide name
(original=false); dynamic/namespace/entry/split-point export original
names. Construction: imports, re-exports, entry facade (only actual
bundle entries, not server-entry markers in chunk), split-point
facade. Type-only exports not filtered in facade expansion (quirk).

Declaration rewriting: dynamic specifiers zip by specifier order to
relative chunk paths. Static imports matched to refs (source +
count + wide locals, fallback source+count); type-only dropped;
same-chunk erased with synthesized imports for barrel-to-elsewhere
bindings and namespace object construction (`const ns = {name: binding}`,
fresh `$`-suffixed claims for external props); cross-chunk kept with
wide-name specifier replacement (default may become named);
external unchanged. Exports: local de-exported/erased; re-exports
kept only if facade needs a provided name (external kept as-is,
same-chunk erased); default function/class de-exported, expression
default → `const <claimed> = <expr>;`. exportNamesOf expands star
excluding default, cycle-safe.

## 6. RSC react plugin

Plugin `jundle:react`, serverDom default `react-server-dom-jundle`.
General transform (module type only): server-entry asset transform,
then client preload transform.

Client reference (use client from server graph): placeholder
`jundle:client-reference:<keyOf(target)>`; per export (skip type-only/
unnamed, star throws exact message, namespace →
createClientModuleProxy, named/default → registerClientReference
throwing stub with exact error text, other kinds skipped unless
default); import from `<serverDom>/server`. Export binding forms:
default / identifier const / `__ref_<n>` + string export.

Server reference (use server from client graph): placeholder
`jundle:server-reference:<keyOf(target)>#<export>` →
createServerReference, import from `<serverDom>/client`; star and
namespace throw exact messages.

Server module in server graph: strip `"use server"` lines anywhere
(regex), append `__registerServerReference(local, placeholder, name)`
for local identifier exports only (re-exports register in defining
module; anonymous default unregistered), import registerServerReference
as __registerServerReference from `<serverDom>/server`.

Asset transforms: server-entry (any bundle/context) and use-client
SSR copy only (client-context graph outside client bundle). Collect
top-level capital function/variable-arrow components (unwrap one
export level; expression bodies wrapped in return block); props/
propNonce capture. Helper name suffix = 6 hex chars of
hash*31 over UTF-16 code units of module id. Server-entry helper
preinits client-entry chunks + preloads deps with nonce from
getNonceRef (`<serverDom>/server`, react-dom preinitModule/preloadModule).
Client helper preloads own client chunk + deps with useNonce
(`<serverDom>/client`) ?? props value/nonce; uncollected capital
export → top-level preload call without nonce. Call injected as first
statement of each component body. Placeholder arrays:
`["jundle:client-entries:<key>"]`, `["jundle:client-entry-deps:<key>"]`,
`["jundle:client-module-preload:<key>"]`.

Placeholder replacement at emit (only if source contains `jundle:` or
client/splitPoint/server-entry): array placeholders expand to public
IDs (client-entries in discovery order via stack DFS over dependents/
clientEntryImports/imports/referenceTarget; deps = static closure
excluding roots; client-module-preload = client chunk + closure
including root; closure DFS preorder deduped). String placeholders:
split at last `#`; server → serverModuleId + suffix; client →
`/<chunk.name>` + suffix. serverModuleId: SHA-256 of root-relative
path, first 8 bytes mapped `BASE62[b % 62]` (modulo quirk preserved).
Client chunk for file: client-bundle modules of file, split-point
preferred.

Manifest virtual modules: reference targets classified by target
context (client wins ties), deduped. In-place `"use server"` modules
are also split points and manifest targets even when no client graph
imports them (a server component may pass an action to a client
component as a prop; React still serializes it through the server
manifest, and the loader must resolve it from the chunk facade).
ssr-manifest: id `/<clientChunk>`,
loader imports SSR-equivalent chunk (same file, non-client bundle,
client context, split-point preferred) else client chunk.
server-functions-manifest: id serverModuleId, loader imports target
chunk. ssr-manifest also exports `serverReferenceExports` (server
module id -> export names, no loaders) for the SSR consumer
manifest's `serverModuleMap`. Entries sorted by localeCompare; dynamicDeps appended;
body `export default {id: () => import(path)}; export const
referenceExports = {id: [names]};` generated before naming, reanalyzed.

clientChunksByServerEntry: roots = client-bundle chunks whose
clientEntryPoints contain server entry; DFS postorder static then
dynamic deps; IDs stored even if empty.

## 7. Source maps

Per-module print with map (file=chunk name, sourcesContent). Line
offsets: cumulative `1 + newline count` per part. Merged map
{version:3, file, sourceRoot:null, sources, sourcesContent, names,
mappings}; sources/names appended without dedupe. VLQ base64 signed
encoding as standard. Splice algorithm: trim excess trailing
semicolons, rebase only first mapped segment and first named segment
(source/name offsets, prev state), place with semicolon padding/
separator rules, track currentLine. Full detail in source-map.ts;
reproduce text-splice exactly for byte-identical maps.

## 8. Type stripping and define

Strip (non-js/jsx only, emit-time, no reanalyze): remove TS interface/
type alias/enum/module/declare-function and declare var/function/class;
unwrap as/satisfies/non-null; erase typeAnnotation/returnType/
typeParameters/typeArguments/implements/accessibility/readonly/
abstract/override/definite; optional=false except Property/
MemberExpression/CallExpression; remove leading `this` param.
Enums/namespaces removed wholesale (no lowering).

Define: parse replacement `export default (<value>);`, unwrap parens,
cache by value string globally, clone per use. Early exit if no
reference root matches (no folding at all). Longest dotted chain
wins; exclusions: assignment left, update parent, identifier in
non-computed property/key/declarator/function/class/import/export
specifier/label/break/continue/catch positions. Single walk: replace
on entry, fold on exit. Constant domain string/number/boolean/null/
undefined; literal/identifier(undefined/NaN/Infinity)/template/
unary/binary/logical/conditional evaluation with JS semantics;
materializable: string/boolean/null/finite non-negative number,
undefined → `void 0`. Fold if (block splice at program level only
without lexical declarations), conditional, logical, binary/unary
(void never folds).

## 9. Zig implementation notes

Insertion-ordered maps everywhere order is observable (nodes, bundles,
entries, dependents, adjacency, SCC, chunk creation, deps). Intern
canonical keys/names in build arena; stable node indices. Yuku Zig
semantic analyze + module_record.collect replace JS semantic model;
reanalyze = native re-analyze after transform. Host bindings:
loadFile/writeFile/runPluginHooks/createResolver/resolve; plugin
hooks crossing to JS must minimize transfer (source text for
transforms, structured args for cross-context/server hooks).
SHA-256 via std.crypto. Sorting: JS UTF-16 code-unit order (byte
order ok for ASCII); localeCompare for manifest entries is the
exception.

## 10. Questionable decisions — discuss before porting blindly

1. **Concurrent linking order nondeterminism**: import/export linking
   and entry loading use Promise.all; node insertion order (hence
   toJSON, topo start, naming collisions) can vary run to run. Zig
   sequential linking is deterministic but may differ from JS output.
   Decide: deterministic order as spec, or replicate concurrency?
2. **addModule replacement doesn't unlink old imports**; setImports
   unlink doesn't account for duplicate refs. Latent reverse-index
   corruption if callers change. Port the invariant, not the bug?
3. **followReference has no cycle guard**; bare reference cycles hang.
4. **Cross-context reference dirty short-circuit**: AST result skips
   JSX/desugar; JSX success skips desugar. Inconsistent with
   buildParsedModule. Likely bug.
5. **Server hook receives original source text**, not transformed
   AST/printed source — define/JSX/desugar changes invisible to it,
   and its result skips define/transform pipeline. Textual directive
   stripping removes `"use server"` lines anywhere in file.
6. **Anonymous default server actions unregistered; star/namespace
   RSC re-exports are build errors** — documented limitations, but
   are they the right product behavior?
7. **Type stripping removes enums/namespaces wholesale** instead of
   lowering or erroring; parameter properties/decorators unhandled.
   Silent wrong output vs loud error?
8. **Define early-exit skips folding** when no define root referenced;
   replacement cache is global across builds; unknown logical operator
   reports changed without replacing.
9. **Facade expansion includes type-only exports**; chunkFileNames
   receives empty deps/clientEntryPoints; manifest sort uses
   localeCompare (locale-dependent output).
10. **serverModuleId modulo-62 mapping** biases distribution and
    8-char truncation risks collisions; client public ID exposes
    chunk file name. Intentional obfuscation tradeoff?
11. **Purity unsoundness**: class heritage/decorators/static blocks,
    getters, pattern defaults, delete/void treated pure. Tree-shaking
    can drop observable effects. Acceptable bundler convention or bug?
12. **Side-effect `true` in package.json falls through to AST**
    instead of deciding; first package.json without field stops walk.
13. **keepModules raw-key bug**: dynamic import of reference node
    keeps reference key, not real module; dropped-module check uses
    raw targets in elimination. Split points seeded live regardless
    of reachability (bundle size vs correctness).
14. **Bundle named `client` breaks owner-string prefix logic**
    (`client:` associations vs module keys). Stringly-typed owners
    vs tagged union in Zig.
15. **Placeholder gate by substring/flags** and placeholder IDs in
    generated source: collision if user code contains `jundle:` strings.
16. **No reanalyze after elimination/specifier rewriting**: semantic
    model stale; later stages must know which parts to trust.
17. **Diagnostics-bearing modules kept whole** in shake, silently.
18. **Chunk naming**: entry chunks unhashed (cache-busting relies on
    client-entry fingerprint only); shared chunk identity changes
    when owner set changes.
