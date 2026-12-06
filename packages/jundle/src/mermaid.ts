import type { BuildResult } from "./types.ts";

/**
 * Render the build's module graphs as a Mermaid treemap
 * (`treemap-beta`): one top-level section per bundle, grouped
 * by sub-graph (the bundle's root graph plus each named
 * environment), then by built chunk, with source modules as
 * leaves sized by their emitted byte size. CSS assets appear
 * under their bundle's sub-graph as their own leaves.
 *
 * Module keys are canonical (`bundle::file` for the root
 * graph, `bundle:environment::file` for a sub-graph); labels
 * show the source file path.
 */
export function createMermaidTreemap(result: BuildResult): string {
  const lines: string[] = ["treemap-beta"];
  const quote = (label: string): string =>
    JSON.stringify(label.replace(/\\/g, "/").replace(/"/g, "'").replace(/\s+/g, " "));

  for (const [bundleName, bundle] of Object.entries(result.manifest.bundles)) {
    lines.push(`  ${quote(bundleName)}`);

    // Sub-graph -> chunk file -> module leaves.
    type Leaf = { label: string; size: number };
    const subgraphs = new Map<string, Map<string, Leaf[]>>();
    const addLeaf = (subgraph: string, chunk: string, leaf: Leaf) => {
      let chunks = subgraphs.get(subgraph);
      if (!chunks) subgraphs.set(subgraph, (chunks = new Map()));
      let leaves = chunks.get(chunk);
      if (!leaves) chunks.set(chunk, (leaves = []));
      leaves.push(leaf);
    };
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

    for (const chunk of bundle.chunks) {
      chunk.modules.forEach((moduleKey, i) => {
        const { subgraph, file } = parseKey(moduleKey);
        addLeaf(subgraph, chunk.file, {
          label: file,
          size: Math.max(1, chunk.moduleSizes?.[i] ?? 1),
        });
      });
    }
    for (const asset of bundle.cssAssets ?? []) {
      const { subgraph } = parseKey(asset.id);
      addLeaf(subgraph, "css assets", {
        label: asset.file,
        size: Math.max(1, asset.size ?? 1),
      });
    }

    const subgraphNames = [...subgraphs.keys()].sort((a, b) =>
      a === "root" ? -1 : b === "root" ? 1 : a.localeCompare(b),
    );
    for (const subgraph of subgraphNames) {
      lines.push(`    ${quote(subgraph)}`);
      const chunks = [...subgraphs.get(subgraph)!.entries()]
        .map(([file, leaves]) => ({
          file,
          leaves: leaves.sort(
            (a, b) => b.size - a.size || a.label.localeCompare(b.label),
          ),
          total: leaves.reduce((sum, leaf) => sum + leaf.size, 0),
        }))
        .sort((a, b) => b.total - a.total || a.file.localeCompare(b.file));
      for (const chunk of chunks) {
        lines.push(`      ${quote(chunk.file)}`);
        for (const leaf of chunk.leaves) {
          lines.push(`        ${quote(leaf.label)}: ${leaf.size}`);
        }
      }
    }
  }
  return lines.join("\n") + "\n";
}
