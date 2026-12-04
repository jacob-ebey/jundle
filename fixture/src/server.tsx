import "server-only";

import "./browser.tsx";
import "./styles.css";
// @ts-ignore - no types
import commonjs from "./commonjs.cjs";
import { Page } from "./page.tsx";
import { callAction, renderLocation } from "./rsc.tsx";

export default {
  async fetch(request: Request) {
    commonjs.test();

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
