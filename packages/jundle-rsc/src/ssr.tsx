import "./async-local-storage.ts";
import "client-only";

import { use } from "react";
import type { ReactFormState } from "react-dom/client";
import { renderToReadableStream } from "react-dom/server";
import { createFromReadableStream } from "react-server-dom-jundle/client";
import { injectRSCPayload } from "rsc-html-stream/server";

import type { Payload } from "./rsc.tsx";

export async function renderHtml(
  stream: ReadableStream<Uint8Array>,
  {
    formState,
    headers: headers_,
    nonce,
    signal,
    status: status_,
  }: {
    formState?: ReactFormState;
    headers?: HeadersInit;
    nonce?: string;
    signal?: AbortSignal;
    status?: number;
  } = {},
) {
  const [streamA, streamB] = stream.tee();
  let payloadPromise: Promise<Payload>;
  function Component() {
    payloadPromise ??= Promise.resolve(createFromReadableStream<Payload>(streamA));
    const payload = use(payloadPromise);
    if (!("root" in payload)) {
      throw new Error("Invalid render payload");
    }
    return payload.root;
  }

  let status = status_ ?? 200;
  let reactHeaders: Headers | undefined;
  const onError = () => {
    status = 500;
  };
  const onHeaders = (headers_: Headers) => {
    reactHeaders = headers_;
  };

  const body = await renderToReadableStream(<Component />, {
    formState,
    nonce,
    onError,
    onHeaders,
    signal,
  });

  const headers = new Headers(headers_);
  for (const [key, value] of reactHeaders ?? []) {
    headers.append(key, value);
  }
  headers.set("Content-Type", "text/html; charset=utf8");

  return new Response(body.pipeThrough(injectRSCPayload(streamB, { nonce })), {
    headers,
    status,
  });
}
