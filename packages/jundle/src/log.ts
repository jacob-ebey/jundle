import { readFileSync } from "node:fs";
import { join } from "node:path";
import { gzipSync } from "node:zlib";

import type { BuildResult, BundleManifest, ChunkManifestEntry, JundleConfig } from "jundle";

type Size = { raw: number; gzip: number };
type Row = {
  bundle: string;
  entry: string;
  chunks: number;
  size: string;
  gzip: string;
  client: string;
};

export function logBuildResult(result: BuildResult, config: JundleConfig = {}): void {
  const kb = (n: number): string => `${Math.round(n / 1024)}kb`;
  const bundles = Object.entries(result.manifest.bundles);

  const fileSize = (bundle: BundleManifest, file: string): Size => {
    const contents = readFileSync(join(bundle.outDir, file));
    return { raw: contents.length, gzip: gzipSync(contents).length };
  };
  const add = (a: Size, b: Size): Size => ({
    raw: a.raw + b.raw,
    gzip: a.gzip + b.gzip,
  });

  // Static-dependency closure (dynamic deps are not initial load).
  const closure = (bundle: BundleManifest, roots: ChunkManifestEntry[]): ChunkManifestEntry[] => {
    const byId = new Map(bundle.chunks.map((c) => [c.id, c]));
    const seen = new Map<string, ChunkManifestEntry>();
    const visit = (chunk: ChunkManifestEntry | undefined): void => {
      if (!chunk || seen.has(chunk.id)) return;
      seen.set(chunk.id, chunk);
      for (const dep of chunk.staticDeps) visit(byId.get(dep));
    };
    roots.forEach(visit);
    return [...seen.values()];
  };
  const chunkSize = (bundle: BundleManifest, chunks: ChunkManifestEntry[]): Size =>
    chunks.reduce((acc, c) => add(acc, fileSize(bundle, c.file)), {
      raw: 0,
      gzip: 0,
    });
  const cssSize = (assetIds: string[]): Size =>
    bundles.reduce<Size>(
      (acc, [, bundle]) => {
        for (const asset of bundle.cssAssets) {
          if (assetIds.includes(asset.id)) acc = add(acc, fileSize(bundle, asset.file));
        }
        return acc;
      },
      { raw: 0, gzip: 0 },
    );

  // "browser::src/home.tsx" -> "src/home.tsx"
  const label = (key: string): string => key.slice(key.indexOf("::") + 2);
  const isBrowser = (name: string): boolean =>
    (config.bundles?.[name]?.platform ?? (name === "browser" ? "browser" : undefined)) ===
    "browser";

  // The client bundle holds the chunks server entries reference.
  const clientBundle = bundles
    .map(([, bundle]) => bundle)
    .find((bundle) =>
      bundles.some(([, b]) =>
        Object.values(b.clientChunksByServerEntry)
          .flat()
          .some((id) => bundle.chunks.some((c) => c.id === id)),
      ),
    );

  const rows: Row[] = [];
  for (const [name, bundle] of bundles) {
    const serverEntries = Object.keys(bundle.clientChunksByServerEntry);

    if (serverEntries.length === 0) {
      const entries = bundle.chunks.filter((c) => c.isEntry);
      for (const entry of entries) {
        const chunks = closure(bundle, [entry]);
        let size = chunkSize(bundle, chunks);
        const cssIds = Object.entries(bundle.cssAssetsByEntry)
          .filter(([key]) => entry.modules.includes(key))
          .flatMap(([, ids]) => ids);
        size = add(size, cssSize([...new Set(cssIds)]));
        rows.push({
          bundle: name,
          entry: label(entry.id),
          chunks: chunks.length,
          size: kb(size.raw),
          gzip: isBrowser(name) ? `${kb(size.gzip)} gzip` : "",
          client: "",
        });
      }

      if (isBrowser(name)) {
        // One line per "use client" chunk (split-point chunks serving
        // a server entry; components with the same server-entry usage
        // merge into one chunk), sized by what it adds beyond the
        // entries' static closure — shared deps are counted above.
        // Entry chunks already have their own row above, even when
        // they are also split points serving a server entry (an
        // assets-import root, a client-entry).
        const entryChunkIds = new Set(closure(bundle, entries).map((c) => c.id));
        const clientModules = bundle.chunks.filter(
          (c) => !c.isEntry && c.isSplitPoint && c.clientEntryPoints.length > 0,
        );
        for (const chunk of clientModules) {
          const chunks = closure(bundle, [chunk]).filter((c) => !entryChunkIds.has(c.id));
          let size = chunkSize(bundle, chunks);
          const cssIds = bundle.cssAssets
            .filter((asset) => chunks.some((c) => c.modules.includes(asset.id)))
            .map((asset) => asset.id);
          size = add(size, cssSize(cssIds));
          rows.push({
            bundle: name,
            entry: chunk.id.startsWith("client-group:") ? chunk.file : label(chunk.id),
            chunks: chunks.length,
            size: kb(size.raw),
            gzip: `${kb(size.gzip)} gzip`,
            client: "",
          });
        }
      }
      continue;
    }

    for (const serverEntry of serverEntries) {
      const ownChunk = bundle.chunks.find((c) => c.modules.includes(serverEntry));
      const ownChunks = ownChunk ? closure(bundle, [ownChunk]) : [];
      const own = chunkSize(bundle, ownChunks);

      // Client assets: "use client-entry" chunks plus the "use client"
      // chunks serving this server entry, with static deps and CSS.
      let client: Size = { raw: 0, gzip: 0 };
      if (clientBundle) {
        const roots = clientBundle.chunks.filter(
          (c) => c.isEntry || c.clientEntryPoints.includes(serverEntry),
        );
        client = chunkSize(clientBundle, closure(clientBundle, roots));
      }
      client = add(client, cssSize(bundle.cssAssetsByServerEntry[serverEntry] ?? []));

      rows.push({
        bundle: name,
        entry: label(serverEntry),
        chunks: ownChunks.length,
        size: kb(own.raw),
        gzip: "",
        client: `client ${kb(client.raw)}  ${kb(client.gzip)} gzip`,
      });
    }
  }

  const width = (key: keyof Row): number => Math.max(...rows.map((r) => String(r[key]).length));
  const [entryW, chunksW, sizeW, gzipW] = [
    width("entry"),
    width("chunks"),
    width("size"),
    width("gzip"),
  ];

  let current: string | undefined;
  for (const row of rows) {
    if (row.bundle !== current) {
      if (current !== undefined) console.log();
      console.log(`${row.bundle}:`);
      current = row.bundle;
    }
    console.log(
      `  ${row.entry.padEnd(entryW)}  ` +
        `${String(row.chunks).padStart(chunksW)} chunks  ` +
        `${row.size.padStart(sizeW)}  ` +
        `${row.gzip.padEnd(gzipW)}  ${row.client}`.trimEnd(),
    );
  }
}
