// @ts-expect-error
import manifest, { referenceExports } from "jundle:server-functions-manifest";

export async function loadServerFunction(id: string) {
  const [chunk, ...nameChunks] = id.split("#");
  const name = nameChunks.join("#");
  if (!referenceExports[chunk]?.some((r: string) => r === name) || !manifest[chunk]) {
    throw new Error("Unknown server function " + id);
  }
  const mod = await manifest[chunk]();
  return mod[name];
}
