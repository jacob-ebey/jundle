import type { ReactFormState } from "react-dom/client";
import { NonceProvider, renderToReadableStream } from "react-server-dom-jundle/server";

import type { ActionRedirect } from "./actions.ts";
import { renderHtml as clientRenderHtml } from "./ssr.tsx" with { env: "react-client" };

export type Payload =
  | {
      action?: Promise<unknown>;
      formState?: ReactFormState;
      root: React.ReactNode;
    }
  | {
      action?: Promise<unknown>;
      formState?: ReactFormState;
      redirect: ActionRedirect;
    };

export function renderHtml(
  root: React.ReactNode,
  {
    action,
    formState,
    headers,
    nonce,
    signal,
    status,
    temporaryReferences,
  }: {
    action?: Promise<unknown>;
    formState?: ReactFormState;
    headers?: HeadersInit;
    nonce?: string;
    signal?: AbortSignal;
    status?: number;
    temporaryReferences?: unknown;
  } = {},
) {
  const payload: Payload = {
    action,
    formState,
    root: <NonceProvider nonce={nonce}>{root}</NonceProvider>,
  };

  const stream = renderToReadableStream(payload, {
    temporaryReferences,
    signal,
  });

  return clientRenderHtml(stream, {
    formState,
    headers,
    nonce,
    signal,
    status,
  });
}

export async function renderLocation(
  request: Request,
  root: React.ReactNode,
  {
    action,
    formState,
    headers,
    nonce,
    redirect,
    status,
    temporaryReferences,
  }: {
    action?: Promise<unknown>;
    formState?: ReactFormState;
    headers?: HeadersInit;
    nonce?: string;
    redirect?: ActionRedirect;
    status?: number;
    temporaryReferences?: unknown;
  } = {},
): Promise<Response> {
  const payload: Payload = redirect
    ? {
        action,
        formState,
        redirect,
      }
    : {
        action,
        formState,
        root: <NonceProvider nonce={nonce}>{root}</NonceProvider>,
      };

  const stream = renderToReadableStream(payload, {
    temporaryReferences,
    signal: request.signal,
  });

  if (request.headers.get("Accept")?.match(/\btext\/x-component\b/)) {
    const responseHeaders = new Headers(headers);
    responseHeaders.set("Content-Type", "text/x-component;charset=utf8");

    return new Response(stream, {
      headers: responseHeaders,
      status,
    });
  }

  if (redirect) {
    const responseHeaders = new Headers(headers);
    responseHeaders.set("Location", redirect.location);

    return new Response("", {
      headers: responseHeaders,
      status: redirect.status,
    });
  }

  return clientRenderHtml(stream, {
    formState,
    headers,
    nonce,
    signal: request.signal,
    status,
  });
}
