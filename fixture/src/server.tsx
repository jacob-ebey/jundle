import "server-only";

import "./browser.tsx";
// @ts-expect-error - no types
import { test } from "./commonjs.cjs";
import { Page } from "./page.tsx";
import { callAction, renderLocation } from "./rsc.tsx";

export default {
  async fetch(request: Request) {
    test();

    const actionResult = await callAction(request);

    const nonce = crypto.randomUUID();
    const csp = `script-src 'self' 'nonce-${nonce}'; style-src 'self' 'nonce-${nonce}';`;

    return renderLocation(request, <Page />, {
      ...actionResult,
      headers: {
        "Content-Security-Policy": csp,
      },
      nonce,
    });
  },
};
