"use server-entry";

import { assets } from "@jundle/remix/server";
import { createController, createRouter, type RouterContext } from "remix/router";
import { asyncContext } from "remix/middleware/async-context";
import { render } from "remix/middleware/render";
import { staticFiles } from "remix/middleware/static";

// The client entry and global styles: the Remix plugin
// auto-injects the assets this server-entry reaches
// (scripts, preloads, and styles) into the render.
import "./browser.ts";
import "./styles.css";

import { AboutPage } from "./routes/about.tsx";
import { HomePage } from "./routes/home.tsx";
import { routes } from "./routes.ts";

const controller = createController(routes, {
  actions: {
    home(context) {
      return context.render(<HomePage />);
    },
    about(context) {
      return context.render(<AboutPage />);
    },
  },
});

export const router = createRouter({
  middleware: [staticFiles("./dist/browser"), asyncContext(), render({ assets })],
});

if (import.meta.env.DEV) {
  router.get("/.well-known/appspecific/com.chrome.devtools.json", () =>
    Response.json({
      root: process.cwd(),
      uuid: crypto.randomUUID(),
    }),
  );
}

router.map(routes, controller);

export default router;

export type AppContext = RouterContext<typeof router>;

declare module "remix" {
  interface RouterTypes {
    context: AppContext;
  }
}
