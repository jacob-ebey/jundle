import type { BuildResult } from "./types.ts";

/**
 * Sonda JSON report (https://sonda.dev), as consumed by the
 * Sonda demo / HTML report. Types mirror Sonda's report
 * format: metadata, resources, connections, dependencies,
 * issues, and sourcemaps.
 */
export type SondaReport = {
  metadata: {
    version: string;
    generatedAt: string;
    integration: string;
    sources: boolean;
    gzip: boolean;
    brotli: boolean;
  };
  resources: SondaResource[];
  connections: SondaConnection[];
  dependencies: { name: string; paths: string[] }[];
  issues: { type: string; severity: string; message: string; data?: unknown }[];
  sourcemaps: { name: string; map: string }[];
};

export type SondaResource = {
  kind: "filesystem" | "sourcemap" | "asset" | "chunk";
  name: string;
  type: "component" | "font" | "image" | "script" | "style" | "other";
  format?: "esm" | "cjs" | "amd" | "umd" | "iife" | "system" | "other";
  uncompressed: number;
  gzip?: number;
  brotli?: number;
  parent?: string | string[] | null;
};

export type SondaConnection = {
  kind: "entrypoint" | "import" | "require" | "dynamic-import" | "sourcemap";
  source: string;
  target: string;
  original: string | null;
};

/**
 * Build a Sonda report from a build result. Each built chunk
 * becomes an `asset` resource named
 * `<bundle>/<sub-graph>/<chunk file>` (a chunk spanning
 * sub-graphs becomes one asset per sub-graph, partitioning its
 * modules), and each source module in it becomes a `chunk`
 * resource sized by its emitted byte size. CSS assets become
 * `asset` resources under their bundle/sub-graph. Static and
 * dynamic chunk dependencies become connections, as do entry
 * points.
 */
export function createSondaReport(result: BuildResult): SondaReport {
  const resources: SondaResource[] = [];
  const connections: SondaConnection[] = [];
  const dependencies = new Map<string, Set<string>>();
  // Chunk id -> asset names (one per sub-graph it spans).
  const assetsByChunkId = new Map<string, string[]>();

  const parseKey = (key: string): { subgraph: string; file: string } => {
    const split = key.indexOf("::");
    if (split < 0) return { subgraph: "root", file: key };
    const head = key.slice(0, split);
    const colon = head.indexOf(":");
    return {
      subgraph: colon < 0 ? "root" : head.slice(colon + 1),
      file: key.slice(split + 2),
    };
  };
  const typeOf = (file: string): SondaResource["type"] => {
    if (/\.(?:css|scss|sass|less)$/.test(file)) return "style";
    if (/\.(?:js|mjs|cjs|ts|mts|cts|tsx|jsx)$/.test(file)) return "script";
    if (/\.(?:png|jpe?g|gif|svg|webp|avif|ico)$/.test(file)) return "image";
    if (/\.(?:woff2?|ttf|otf|eot)$/.test(file)) return "font";
    return "other";
  };
  const noteDependency = (file: string) => {
    const marker = "node_modules/";
    const at = file.lastIndexOf(marker);
    if (at < 0) return;
    const rest = file.slice(at + marker.length);
    const parts = rest.split("/");
    const name = parts[0]?.startsWith("@") ? parts.slice(0, 2).join("/") : parts[0];
    if (!name) return;
    const path = file.slice(0, at + marker.length + name.length);
    let paths = dependencies.get(name);
    if (!paths) dependencies.set(name, (paths = new Set()));
    paths.add(path);
  };

  for (const [bundleName, bundle] of Object.entries(result.manifest.bundles)) {
    for (const chunk of bundle.chunks) {
      const bySubgraph = new Map<string, { file: string; size: number }[]>();
      chunk.modules.forEach((moduleKey, i) => {
        const { subgraph, file } = parseKey(moduleKey);
        let modules = bySubgraph.get(subgraph);
        if (!modules) bySubgraph.set(subgraph, (modules = []));
        modules.push({ file, size: chunk.moduleSizes?.[i] ?? 0 });
        noteDependency(file);
      });
      const assetNames: string[] = [];
      for (const [subgraph, modules] of bySubgraph) {
        const assetName = `${bundleName}/${subgraph}/${chunk.file}`;
        assetNames.push(assetName);
        resources.push({
          kind: "asset",
          name: assetName,
          type: typeOf(chunk.file),
          uncompressed: modules.reduce((sum, m) => sum + m.size, 0),
          gzip: 0,
          brotli: 0,
        });
        for (const module of modules) {
          resources.push({
            kind: "chunk",
            name: module.file,
            type: typeOf(module.file),
            format: typeOf(module.file) === "script" ? "esm" : "other",
            uncompressed: module.size,
            gzip: 0,
            brotli: 0,
            parent: assetName,
          });
        }
        if (chunk.isEntry) {
          connections.push({
            kind: "entrypoint",
            source: assetName,
            target: parseKey(chunk.id).file,
            original: null,
          });
        }
      }
      assetsByChunkId.set(chunk.id, assetNames);
    }
    for (const asset of bundle.cssAssets ?? []) {
      const { subgraph } = parseKey(asset.id);
      resources.push({
        kind: "asset",
        name: `${bundleName}/${subgraph}/${asset.file}`,
        type: "style",
        uncompressed: asset.size ?? 0,
        gzip: 0,
        brotli: 0,
      });
      for (const moduleKey of asset.modules) noteDependency(parseKey(moduleKey).file);
    }
  }

  // Chunk dependency connections, after every asset exists.
  for (const bundle of Object.values(result.manifest.bundles)) {
    for (const chunk of bundle.chunks) {
      const sources = assetsByChunkId.get(chunk.id) ?? [];
      const link = (deps: string[], kind: SondaConnection["kind"]) => {
        for (const dep of deps) {
          for (const source of sources) {
            for (const target of assetsByChunkId.get(dep) ?? []) {
              if (source !== target) {
                connections.push({ kind, source, target, original: null });
              }
            }
          }
        }
      };
      link(chunk.staticDeps, "import");
      link(chunk.dynamicDeps, "dynamic-import");
    }
  }

  return {
    metadata: {
      version: "0.0.0",
      generatedAt: new Date().toISOString(),
      integration: "unknown",
      sources: false,
      gzip: false,
      brotli: false,
    },
    resources: resources.sort((a, b) => a.name.localeCompare(b.name)),
    connections,
    dependencies: [...dependencies.entries()]
      .map(([name, paths]) => ({ name, paths: [...paths].sort() }))
      .sort((a, b) => a.name.localeCompare(b.name)),
    issues: [],
    sourcemaps: [],
  };
}
