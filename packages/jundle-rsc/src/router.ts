import { startTransition } from "react";
import { createFromFetch } from "react-server-dom-jundle/client";

import type { Hydrated } from "./hydrate.tsx";
import type { Payload } from "./rsc.tsx";

export type OptOutFunction = (event: NavigateEvent) => boolean;

export type RouterOptions = {
  optOut?: OptOutFunction;
};

export function installRouter(
  hydrated: Hydrated,
  { optOut }: RouterOptions = {},
) {
  const controller = new AbortController();
  window.navigation.addEventListener(
    "navigate",
    (event) => {
      if (
        !event.canIntercept ||
        event.formData ||
        event.defaultPrevented ||
        event.downloadRequest
      ) {
        return;
      }

      const url = new URL(event.destination.url);
      if (url.origin !== location.origin) return;

      if (optOut?.(event)) return;

      const source = event.sourceElement;
      if (
        source instanceof Element &&
        source.closest('[data-router="false"]')
      ) {
        return;
      }

      event.intercept({
        async handler() {
          const task = hydrated.startAsyncTask();

          const payloadPromise = createFromFetch<Payload>(
            fetch(url, {
              cache:
                event.navigationType === "traverse"
                  ? "force-cache"
                  : event.navigationType === "reload"
                    ? "no-cache"
                    : "default",
              headers: {
                Accept: "text/x-component",
              },
              referrerPolicy: "same-origin",
            }),
          );

          await payloadPromise.catch(() => {});

          if (hydrated.endAsyncTask(task)) {
            startTransition(() => hydrated.setPayloadPromise(payloadPromise));
          }
        },
      });
    },
    {
      signal: controller.signal,
    },
  );

  return () => controller.abort();
}
