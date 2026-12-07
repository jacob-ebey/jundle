"use client-entry";

import { hydrate } from "@solidjs/web";

import { Router } from "./router.ts";

hydrate(
  () => <Router>{(props) => <>{props.children}</>}</Router>,
  document.getElementById("app")!,
);
