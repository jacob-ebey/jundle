import "server-only";

import "./browser.tsx";
import "./styles.css";
// @ts-ignore - no types
import commonjs from "./commonjs.cjs";
import { About } from "./about.tsx";
import { Home } from "./home.tsx";
import { callAction, renderLocation } from "./rsc.tsx";

export default {
  async fetch(request: Request) {
    commonjs.test();

    const actionResult = await callAction(request);

    const nonce = crypto.randomUUID();
    const csp = `script-src 'self' 'nonce-${nonce}'; style-src 'self' 'nonce-${nonce}';`;

    let root: React.ReactNode;
    switch (new URL(request.url).pathname.replace(/\/$/, "")) {
      case "/about":
        root = <About />;
        break;
      default:
        root = <Home />;
        break;
    }

    return renderLocation(request, root, {
      ...actionResult,
      headers: {
        "Content-Security-Policy": csp,
      },
      nonce,
    });
  },
};
