import "./webpack-polyfill.ts";
import type { ReactFormState } from "react-dom/client";
import {
  createTemporaryReferenceSet as RSDSCreateTemporaryReferenceSet,
  decodeAction as RSDSDecodeAction,
  decodeFormState as RSDSDecodeFormState,
  decodeReply as RSDSDecodeReply,
  prerender as RSDSPrerender,
  registerClientReference as RSDSRegisterClientReference,
  registerServerReference as RSDSRegisterServerReference,
  renderToReadableStream as RSDSRenderToReadableStream,
  // @ts-expect-error
} from "react-server-dom-webpack/server.browser";

import {
  createClientManifest,
  createServerManifest,
} from "./server-manifest.ts";

export { loadServerFunction } from "./load-server-function.ts";
export { getNonceRef, NonceProvider } from "./nonce.tsx";

export type DebugChannel = {
  readable?: ReadableStream<Uint8Array>;
  writable?: WritableStream<Uint8Array>;
};

export type EncodeOptions = {
  debugChannel?: DebugChannel;
  environmentName?: string | (() => string);
  filterStackFrame?: (url: string, functionName: string) => boolean;
  identifierPrefix?: string;
  onError?: (error: unknown) => void;
  onPostpone?: (reason: string) => void;
  startTime?: number;
  signal?: AbortSignal;
  temporaryReferences?: unknown;
};

export function renderToReadableStream(data: unknown, options?: EncodeOptions) {
  return RSDSRenderToReadableStream(data, createClientManifest(), options);
}

export type Prerendered = {
  prelude: ReadableStream<Uint8Array>;
};

export function prerender(
  model: unknown,
  options: EncodeOptions,
): Promise<Prerendered> {
  return RSDSPrerender(model, createClientManifest(), options);
}

export function registerClientReference<T>(
  proxy: T,
  id: string,
  name: string,
): T {
  return RSDSRegisterClientReference(proxy, id, name);
}

export function registerServerReference<T>(
  ref: T,
  id: string,
  name: string,
): T {
  return RSDSRegisterServerReference(ref, id, name);
}

export type DecodeOptions = {
  temporaryReferences?: unknown;
  arraySizeLimit?: number;
};

export function decodeReply(
  body: string | FormData,
  options?: DecodeOptions,
): Promise<unknown[]> {
  return RSDSDecodeReply(body, createServerManifest(), options);
}

export function decodeAction(body: FormData): Promise<() => Promise<void>> {
  return RSDSDecodeAction(body, createServerManifest());
}

export function decodeFormState(
  actionResult: unknown,
  body: FormData,
): Promise<ReactFormState | undefined> {
  return RSDSDecodeFormState(actionResult, body, createServerManifest());
}

export function createTemporaryReferenceSet(): unknown {
  return RSDSCreateTemporaryReferenceSet();
}
