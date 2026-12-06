"use client-entry";
import "client-only";

import { hydrate } from "@jundle/rsc/hydrate";
import { installRouter } from "@jundle/rsc/router";

hydrate().then(installRouter);
