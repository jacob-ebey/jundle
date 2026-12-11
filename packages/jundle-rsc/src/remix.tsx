import type { ReactFormState } from "react-dom/client";
import { Renderer, renderWith } from "remix/middleware/render";
import { createContextKey, type Middleware } from "remix/router";

import { callAction, type CallActionResult } from "./actions.tsx";
import { renderLocation } from "./rsc.tsx";

export type ReactSecurityPolicy = { csp: string; nonce: string };

// TODO: This needs to be re-exported from remix, remove one available and code is portable.
export interface ContextKey<value> {
  defaultValue?: value;
}

const CallActionResult = createContextKey<CallActionResult | undefined>(undefined);
export const ReactSecurityPolicy: ContextKey<ReactSecurityPolicy> =
  createContextKey<ReactSecurityPolicy>();

export function reactActions(): Middleware {
  return async (c, next) => {
    if (c.request.method === "POST") {
      const callActionResult = await callAction(c.request);

      if (typeof callActionResult !== "undefined") {
        c.set(CallActionResult, callActionResult);
      }
    }
    return next();
  };
}

export function reactRenderer(Layout?: React.ComponentType<{ children?: React.ReactNode }>) {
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
          callActionResult = c.get(CallActionResult) as CallActionResult | undefined;
        } catch {}
        let securityPolicy: ReactSecurityPolicy | undefined;
        try {
          securityPolicy = c.get(ReactSecurityPolicy) as ReactSecurityPolicy | undefined;
        } catch {}
        const headers = new Headers(headers_);
        if (securityPolicy?.csp && !headers.has("Content-Security-Policy")) {
          headers.set("Content-Security-Policy", securityPolicy.csp);
        }

        const rendered = Layout ? <Layout>{root}</Layout> : root;

        return renderLocation(c.request, rendered, {
          headers,
          nonce: securityPolicy?.nonce,
          ...callActionResult,
          ...options,
        });
      },
  );
}
