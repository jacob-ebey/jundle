import type { JundleConfig } from "./types.ts";

export { build } from "./build.ts";
export { logBuildResult } from "./log.ts";
export { createMermaidTreemap } from "./mermaid.ts";
export * from "./types.ts";

export function defineConfig(
  config:
    | JundleConfig
    | Promise<JundleConfig>
    | (() => JundleConfig | Promise<JundleConfig>),
) {
  return config;
}
