import "./webpack-polyfill.ts";
import {
  createFromFetch as RSDCCreateFromFetch,
  createFromReadableStream as RSDCCreateFromReadableStream,
  createServerReference as RSDCCreateServerReference,
  createTemporaryReferenceSet as RSDCCreateTemporaryReferenceSet,
  encodeReply as RSDCEncodeReply,
  registerServerReference as RSDCRegisterServerReference,
  // @ts-expect-error
} from "react-server-dom-webpack/client.node";

import { createServerConsumerManifest } from "./client-manifest.ts";
export { useNonce } from "./nonce-client.tsx";

export type CallServerFunction = (id: string, args: unknown[]) => Promise<unknown>;

export type DebugChannel = {
  readable?: ReadableStream<Uint8Array>;
};

export type DecodeOptions = {
  callServer?: CallServerFunction;
  debugChannel?: DebugChannel;
  encodeFormAction?: EncodeFormActionFunction;
  endTime?: number;
  environmentName?: string;
  findSourceMapURL?: (filename: string, env: string) => string | null;
  replayConsoleLogs?: boolean;
  startTime?: number;
  temporaryReferences?: unknown;
  unstable_allowPartialStream?: boolean;
};

declare global {
  var defaultCallServer: CallServerFunction | undefined;
}

export function setCallServer(callServer: CallServerFunction) {
  globalThis.defaultCallServer = callServer;
}

export function createFromFetch<T = unknown>(
  promiseForResponse: Promise<Response>,
  options?: DecodeOptions,
): Promise<T> {
  return Promise.resolve(
    RSDCCreateFromFetch(promiseForResponse, {
      callServer: globalThis.defaultCallServer,
      serverConsumerManifest: createServerConsumerManifest(),
      ...options,
    }),
  );
}

export function createFromReadableStream<T = unknown>(
  stream: ReadableStream<Uint8Array>,
  options?: DecodeOptions,
): Promise<T> {
  return Promise.resolve(
    RSDCCreateFromReadableStream(stream, {
      callServer: globalThis.defaultCallServer,
      serverConsumerManifest: createServerConsumerManifest(),
      ...options,
    }),
  );
}

export type EncodeFormActionFunction = (
  id: string,
  // TODO: probably args can be non-array values, but keep this aligned with encode/decodeReply for now
  args: Promise<unknown[]>,
) => ReactCustomFormAction;

export type ReactCustomFormAction = {
  name?: string;
  action?: string;
  encType?: string;
  method?: string;
  target?: string;
  data?: FormData | null;
};

export function createServerReference(
  id: string,
  callServer?: CallServerFunction,
  encodeFormAction?: EncodeFormActionFunction,
  findSourceMapURL?: (filename: string, env: string) => unknown,
  functionName?: string,
) {
  return RSDCCreateServerReference(
    id,
    callServer ??
      (async (refId: string, args: unknown[]) => {
        if (!globalThis.defaultCallServer) {
          throw new Error("callServer is not set: call setCallServer first");
        }
        return globalThis.defaultCallServer(refId, args);
      }),
    encodeFormAction,
    findSourceMapURL,
    functionName,
  );
}

export function createTemporaryReferenceSet(): unknown {
  return RSDCCreateTemporaryReferenceSet();
}

export type EncodeOptions = {
  signal?: AbortSignal;
  temporaryReferences?: unknown;
};

export function encodeReply(
  value: unknown,
  options?: EncodeOptions,
): Promise<ReadableStream<Uint8Array>> {
  return RSDCEncodeReply(value, options);
}

export function registerServerReference(reference: unknown, id: string) {
  return RSDCRegisterServerReference(reference, id);
}
