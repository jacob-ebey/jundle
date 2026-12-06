import "server-only";

import {
  ReactSecurityPolicy,
  reactActions,
  reactRenderer,
} from "@jundle/rsc/remix";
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
      c.set(ReactSecurityPolicy, {
        csp: `script-src 'self' 'nonce-${nonce}'; style-src 'self' 'nonce-${nonce}' https://fonts.googleapis.com; font-src 'self' 'nonce-${nonce}' https://fonts.gstatic.com`,
        nonce,
      });
      return next();
    },
    cop(),
    reactActions(),
    reactRenderer(Document),
  ],
} as const);

router.route("ANY", "/", async (c) => c.render(<Home />));
router.route("ANY", "/about", async (c) => c.render(<About />));

export type AppContext = RouterContext<typeof router>;

declare module "remix" {
  interface RouterTypes {
    context: AppContext;
  }
}

export default router;
