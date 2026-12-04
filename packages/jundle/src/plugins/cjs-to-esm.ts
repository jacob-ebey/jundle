import type { JundlePlugin } from "../types.ts";

export function cjsToEsm(): JundlePlugin {
  return { name: "jundle:cjs-to-esm" };
}
