import type { JundlePlugin } from "../types.ts";

export type ReactPluginOptions = {
  serverDom?: string;
};

export function react(options: ReactPluginOptions = {}): JundlePlugin {
  return { name: "jundle:react", ...({ options } as object) } as JundlePlugin;
}
