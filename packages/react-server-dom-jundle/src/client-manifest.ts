// @ts-expect-error - virtual module provided by the app build
import ssrManifest, { serverReferenceExports } from "jundle:ssr-manifest";

import { registerManifestLoaders } from "./manifest-loaders.ts";

const loaders = ssrManifest as Record<string, () => Promise<Record<string, unknown>>>;
const serverExports = serverReferenceExports as Record<string, string[]>;
registerManifestLoaders(loaders);

export function createServerConsumerManifest() {
  return {
    moduleMap: Object.fromEntries(
      Object.keys(loaders).map((id) => [id, { "*": { id, chunks: [], name: "*" } }]),
    ),
    // Server references serialized into the flight payload
    // (e.g. an action passed from a server component to a
    // client component) resolve through this map during SSR
    // decoding; the loader registry serves the module itself.
    serverModuleMap: Object.fromEntries(
      Object.entries(serverExports).flatMap(([id, names]) =>
        names.map((name) => [`${id}#${name}`, { id, chunks: [], name, async: true }]),
      ),
    ),
    moduleLoading: null,
  };
}
