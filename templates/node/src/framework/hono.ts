import type {} from "hono";
import { createMiddleware } from "hono/factory";
import type { ReactFormState } from "react-dom/client";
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

export function reactRenderer() {
  return createMiddleware<{
    Variables: {
      csp?: string;
      nonce?: string;
    };
  }>((c, next) => {
    c.setRenderer((root, { headers: headers_, ...options } = {}) => {
      const csp = c.get("csp");
      const nonce = c.get("nonce");
      const headers = new Headers(headers_);
      if (csp && !headers.has("Content-Security-Policy")) {
        headers.set("Content-Security-Policy", csp);
      }

      return renderLocation(c.req.raw, root, { headers, nonce, ...options });
    });
    return next();
  });
}
