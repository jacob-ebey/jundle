import serverFunctions, {
  referenceExports as serverReferenceExports,
  // @ts-expect-error - virtual module provided by the app build
} from "jundle:server-functions-manifest";
import ssrManifest, {
  referenceExports as clientReferenceExports,
  // @ts-expect-error - virtual module provided by the app build
} from "jundle:ssr-manifest";

import { registerManifestLoaders } from "./manifest-loaders.ts";

const clientLoaders = ssrManifest as Record<string, () => Promise<Record<string, unknown>>>;
const serverLoaders = serverFunctions as Record<string, () => Promise<Record<string, unknown>>>;
registerManifestLoaders(serverLoaders);

function manifestEntries(
  loaders: Record<string, unknown>,
  referenceExports: Record<string, string[]>,
  extra: Record<string, unknown> = {},
) {
  return Object.fromEntries(
    Object.keys(loaders).flatMap((id) =>
      (referenceExports[id] ?? ["*"]).map((name) => [
        `${id}#${name}`,
        { id, chunks: [id, id], name, ...extra },
      ]),
    ),
  );
}

export function createClientManifest() {
  return manifestEntries(clientLoaders, clientReferenceExports as Record<string, string[]>, {
    async: true,
  });
}

export function createServerManifest() {
  return manifestEntries(serverLoaders, serverReferenceExports as Record<string, string[]>, {
    async: true,
  });
}
