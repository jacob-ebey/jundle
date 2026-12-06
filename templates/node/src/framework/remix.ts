import type { ReactFormState } from "react-dom/client";
import { Renderer, renderWith } from "remix/middleware/render";
import { createContextKey, type Middleware } from "remix/router";

import { callAction, renderLocation, type CallActionResult } from "./rsc.tsx";

export type ReactSecurityPolicy = { csp: string; nonce: string };

const CallActionResult = createContextKey<CallActionResult | undefined>();
export const ReactSecurityPolicy = createContextKey<ReactSecurityPolicy>();

export function reactActions(): Middleware {
  return async (c, next) => {
    if (c.request.method === "POST") {
      const callActionResult = await callAction(c.request);
      c.set(CallActionResult, callActionResult);
    }
    return next();
  };
}

export function reactRenderer() {
  return renderWith(
    (
      c,
    ): Renderer<
      React.ReactNode,
      {
        action?: Promise<unknown>;
        formState?: ReactFormState;
        headers?: HeadersInit;
        nonce?: string;
        status?: number;
        temporaryReferences?: unknown;
      }
    > =>
      (root, { headers: headers_, ...options } = {}) => {
        let callActionResult: CallActionResult | undefined;
        try {
          callActionResult = c.get(CallActionResult) as
            CallActionResult | undefined;
        } catch {}
        let securityPolicy: ReactSecurityPolicy | undefined;
        try {
          securityPolicy = c.get(ReactSecurityPolicy) as
            ReactSecurityPolicy | undefined;
        } catch {}
        const headers = new Headers(headers_);
        if (securityPolicy?.csp && !headers.has("Content-Security-Policy")) {
          headers.set("Content-Security-Policy", securityPolicy.csp);
        }

        return renderLocation(c.request, root, {
          headers,
          nonce: securityPolicy?.nonce,
          ...callActionResult,
          ...options,
        });
      },
  );
}
