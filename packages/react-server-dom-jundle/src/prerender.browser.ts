import "./webpack-polyfill.ts";
import {
  prerender as RSDSPrerender,
  // @ts-ignore
} from "react-server-dom-webpack/static.browser";

import { createClientManifest } from "./server-manifest.ts";
import type { EncodeOptions } from "./server.browser.ts";

export type { EncodeOptions };

export type Prerendered = {
  prelude: ReadableStream<Uint8Array>;
};

export function prerender(model: unknown, options: EncodeOptions): Promise<Prerendered> {
  return RSDSPrerender(model, createClientManifest(), options);
}
