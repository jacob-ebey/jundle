import type {} from "hono";
import { createMiddleware } from "hono/factory";
import type { ReactFormState } from "react-dom/client";

import { callAction, type CallActionResult } from "./actions.tsx";
import { renderLocation } from "./rsc.tsx";

declare module "hono" {
  interface ContextRenderer {
    (
      root: React.ReactNode,
      options?: {
        action?: Promise<unknown>;
        formState?: ReactFormState;
        headers?: HeadersInit;
        nonce?: string;
        status?: number;
        temporaryReferences?: unknown;
      },
    ): Response | Promise<Response>;
  }
}

export function reactActions() {
  return createMiddleware<{
    Variables: {
      callActionResult?: CallActionResult;
    };
  }>(async (c, next) => {
    if (c.req.method === "POST") {
      const callActionResult = await callAction(c.req.raw);
      c.set("callActionResult", callActionResult);
    }
    return next();
  });
}

export function reactRenderer(Layout?: React.ComponentType<{ children?: React.ReactNode }>) {
  return createMiddleware<{
    Variables: {
      callActionResult?: CallActionResult;
      csp?: string;
      nonce?: string;
    };
  }>((c, next) => {
    c.setRenderer((root, { headers: headers_, ...options } = {}) => {
      const callActionResult = c.get("callActionResult");
      const csp = c.get("csp");
      const nonce = c.get("nonce");
      const headers = new Headers(headers_);
      if (csp && !headers.has("Content-Security-Policy")) {
        headers.set("Content-Security-Policy", csp);
      }

      const rendered = Layout ? <Layout>{root}</Layout> : root;

      return renderLocation(c.req.raw, rendered, {
        headers,
        nonce,
        ...callActionResult,
        ...options,
      });
    });
    return next();
  });
}
