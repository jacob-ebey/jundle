// @ts-expect-error - virtual module provided by the app build
import ssrManifest from "jundle:ssr-manifest";

import { registerManifestLoaders } from "./manifest-loaders.ts";

const loaders = ssrManifest as Record<string, () => Promise<Record<string, unknown>>>;
registerManifestLoaders(loaders);

export function createServerConsumerManifest() {
  return {
    moduleMap: Object.fromEntries(
      Object.keys(loaders).map((id) => [id, { "*": { id, chunks: [], name: "*" } }]),
    ),
    serverModuleMap: {},
    moduleLoading: null,
  };
}
