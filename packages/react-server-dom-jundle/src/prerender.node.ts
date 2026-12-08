import "./webpack-polyfill.ts";
import {
  prerender as RSDSPrerender,
  // @ts-ignore
} from "react-server-dom-webpack/static.node";

import { createClientManifest } from "./server-manifest.ts";
import type { EncodeOptions } from "./server.node.ts";

export type { EncodeOptions };

export type Prerendered = {
  prelude: ReadableStream<Uint8Array>;
};

export function prerender(model: unknown, options: EncodeOptions): Promise<Prerendered> {
  return RSDSPrerender(model, createClientManifest(), options);
}
