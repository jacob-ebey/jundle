import { startTransition } from "react";
import { createFromFetch } from "react-server-dom-jundle/client";

import type { Hydrated } from "./hydrate.tsx";
import { createPayloadFetcher } from "./payload-fetch.ts";
import type { Payload } from "./rsc.tsx";

export type OptOutFunction = (event: NavigateEvent) => boolean;

export type RouterOptions = {
  optOut?: OptOutFunction;
};

export function installRouter(hydrated: Hydrated, { optOut }: RouterOptions = {}) {
  const controller = new AbortController();
  // One payload fetch at a time, shared by user
  // navigations and HMR refetches: starting a new one
  // aborts the in-flight one, so a superseded fetch cannot
  // commit a stale payload after the newer one.
  const payloadFetcher = createPayloadFetcher();
  window.navigation.addEventListener(
    "navigate",
    (event) => {
      if (
        !event.canIntercept ||
        // A reload must reload the document (fresh HTML and
        // assets, e.g. after an HMR full-reload), not swap in
        // a flight payload rendered by a newer generation
        // into the old React tree.
        event.navigationType === "reload" ||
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
      if (source instanceof Element && source.closest('[data-router="false"]')) {
        return;
      }

      event.intercept({
        async handler() {
          const task = hydrated.startAsyncTask();

          const payloadPromise = createFromFetch<Payload>(
            payloadFetcher.fetch(url, {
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

          // Awaiting a fetch aborted by a newer payload
          // fetch (an HMR refetch, or a newer navigation)
          // rejects with AbortError, which rejects the
          // intercept handler and cancels the navigation —
          // the URL stays put, as with a failed fetch today.
          await payloadPromise;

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

  // Dev HMR: when the server changes but the browser does
  // not, the dev server broadcasts a full-reload. Refetch
  // the flight payload for the current location instead of
  // reloading the document. Unchanged client components
  // keep their module identity (and state); changed ones
  // load at their new version. The refetch goes through
  // the shared payload fetcher, so it aborts (and is
  // aborted by) an in-flight navigation instead of racing
  // it: whichever started last is the one that commits.
  import.meta.hot?.on("jundle:full-reload", () => {
    const task = hydrated.startAsyncTask();
    const payloadPromise = Promise.resolve(
      createFromFetch<Payload>(
        payloadFetcher.fetch(location.href, {
          cache: "no-cache",
          headers: { Accept: "text/x-component" },
        }),
      ),
    );
    payloadPromise.then(
      () => {
        if (hydrated.endAsyncTask(task)) {
          startTransition(() => hydrated.setPayloadPromise(payloadPromise));
        }
      },
      (error) => {
        // Aborted by a newer payload fetch: that fetch
        // supersedes this refetch, so nothing to do — and
        // definitely not a document reload.
        if (error instanceof Error && error.name === "AbortError") return;
        location.reload();
      },
    );
    return true;
  });

  return () => {
    controller.abort();
    payloadFetcher.abort();
  };
}
