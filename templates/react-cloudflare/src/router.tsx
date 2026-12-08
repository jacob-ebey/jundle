import "server-only";

import { ReactSecurityPolicy, reactActions, reactRenderer } from "@jundle/rsc/remix";
import { createRouter, type RouterContext } from "remix/router";
import { cop } from "remix/middleware/cop";

import "./browser.tsx";
import "./styles.css";

import { Document } from "./components/document.tsx";
import { About } from "./routes/about.tsx";
import { Home } from "./routes/home.tsx";

const router = createRouter({
  middleware: [
    (c, next) => {
      const nonce = crypto.randomUUID();
      const csp = [
        `script-src 'self' 'nonce-${nonce}'${import.meta.env.DEV ? " 'unsafe-eval'" : ""}`,
        `style-src 'self' 'nonce-${nonce}' https://fonts.googleapis.com`,
        `font-src 'self' https://fonts.gstatic.com`,
      ].join("; ");

      c.set(ReactSecurityPolicy, {
        csp,
        nonce,
      });
      return next();
    },
    cop(),
    reactActions(),
    reactRenderer(Document),
  ],
} as const);

if (import.meta.env.DEV) {
  router.get("/.well-known/appspecific/com.chrome.devtools.json", () =>
    Response.json({
      root: typeof process !== "undefined" && process.cwd ? process.cwd() : "/",
      uuid: crypto.randomUUID(),
    }),
  );
}

router.route("ANY", "/", async (c) => c.render(<Home />));
router.route("ANY", "/about", async (c) => c.render(<About />));

export type AppContext = RouterContext<typeof router>;

declare module "remix" {
  interface RouterTypes {
    context: AppContext;
  }
}

export default {
  fetch(request: Request): Promise<Response> {
    return router.fetch(request);
  },
};
