import type { ReactFormState } from "react-dom/client";
import {
  createTemporaryReferenceSet,
  decodeAction,
  decodeFormState,
  decodeReply,
  loadServerFunction,
  NonceProvider,
  renderToReadableStream,
} from "react-server-dom-jundle/server";

import { renderHtml as clientRenderHtml } from "./ssr.tsx" with { env: "react-client" };

export type Payload = {
  action?: Promise<unknown>;
  formState?: ReactFormState;
  root: React.ReactNode;
};

export function renderHtml(
  root: React.ReactNode,
  {
    action,
    formState,
    headers,
    nonce,
    signal,
    temporaryReferences,
  }: {
    action?: Promise<unknown>;
    formState?: ReactFormState;
    headers?: HeadersInit;
    nonce?: string;
    signal?: AbortSignal;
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
    status,
    temporaryReferences,
  }: {
    action?: Promise<unknown>;
    formState?: ReactFormState;
    headers?: HeadersInit;
    nonce?: string;
    status?: number;
    temporaryReferences?: unknown;
  } = {},
): Promise<Response> {
  const payload: Payload = {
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

  return clientRenderHtml(stream, {
    formState,
    headers,
    nonce,
    signal: request.signal,
  });
}

export type CallActionResult = {
  action?: Promise<unknown>;
  formState?: ReactFormState;
  temporaryReferences?: unknown;
};

export async function callAction(request: Request): Promise<CallActionResult | undefined> {
  if (request.method !== "POST") return;

  const actionId = request.headers.get("X-Action-Id");
  const contentType = request.headers.get("Content-Type");
  const isFormData = contentType && contentType.match(/\bmultipart\/form-data\b/);
  if (actionId) {
    try {
      const bodyPromise =
        isFormData || contentType?.match(/\bapplication\/x-www-form-urlencoded\b/)
          ? request.formData()
          : request.text();

      const temporaryReferences = createTemporaryReferenceSet();
      const [func, args] = await Promise.all([
        loadServerFunction(actionId),
        bodyPromise.then((body) => decodeReply(body, { temporaryReferences })),
      ]);
      const action = Promise.resolve(func(...args));
      await action.catch(() => {});
      return { action, temporaryReferences };
    } catch (reason) {
      return { action: Promise.reject(reason) };
    }
  } else if (isFormData) {
    const body = await request.formData();
    const action = await decodeAction(body);
    try {
      const result = await action();
      const formState = await decodeFormState(result, body);
      return { formState };
    } catch {}
  }
}
