import type { JundleConfig } from "./types.ts";

export { build } from "./build.ts";
export { watch } from "./watch.ts";
export { dev } from "./dev.ts";
export { logBuildResult } from "./log.ts";
export { createSondaReport } from "./sonda.ts";
export type { SondaConnection, SondaReport, SondaResource } from "./sonda.ts";
export * from "./types.ts";

export function defineConfig(
  config: JundleConfig | Promise<JundleConfig> | (() => JundleConfig | Promise<JundleConfig>),
) {
  return config;
}
