"use client-entry";
import "client-only";

import { hydrate } from "./framework/hydrate.tsx";
import { installRouter } from "./framework/router.ts";

hydrate().then(installRouter);
