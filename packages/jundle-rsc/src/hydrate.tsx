import { startTransition, StrictMode, use, useState } from "react";
import { hydrateRoot, type HydrationOptions, type Root } from "react-dom/client";
import {
  createFromFetch,
  createFromReadableStream,
  createTemporaryReferenceSet,
  encodeReply,
  setCallServer,
  type CallServerFunction,
} from "react-server-dom-jundle/client";
import { rscStream } from "rsc-html-stream/client";

import type { Payload } from "./rsc.tsx";

export type Hydrated = {
  get id(): number;
  root: Root;
  setPayloadPromise: React.Dispatch<React.SetStateAction<Promise<Payload>>>;
  startAsyncTask(): unknown;
  endAsyncTask(task: unknown): boolean;
};

export async function hydrate({
  callServer,
  ...options
}: Omit<HydrationOptions, "formState"> & {
  callServer?: CallServerFunction;
} = {}): Promise<Hydrated> {
  let id = 0;
  let setPayloadPromise: React.Dispatch<React.SetStateAction<Promise<Payload>>>;

  setCallServer(
    callServer ??
      (async (actionId, args) => {
        const task = hydrated.startAsyncTask();

        const temporaryReferences = createTemporaryReferenceSet();
        const body = await encodeReply(args, { temporaryReferences });
        const payloadPromise = Promise.resolve(
          createFromFetch<Payload>(
            fetch(location.href, {
              body,
              headers: {
                Accept: "text/x-component",
                "X-Action-Id": actionId,
              },
              method: "post",
            }),
            { temporaryReferences },
          ),
        );

        const payload = await payloadPromise;

        if (hydrated.endAsyncTask(task)) {
          startTransition(() => setPayloadPromise(payloadPromise));
        }

        return payload.action;
      }),
  );

  let initialPromise = Promise.resolve(createFromReadableStream<Payload>(rscStream));
  function Component() {
    const [payloadPromise, setPayloadPromise_] = useState(initialPromise);
    setPayloadPromise = setPayloadPromise_;

    const payload = use(payloadPromise);
    return payload.root;
  }

  const payload = await initialPromise;

  const root = hydrateRoot(
    document,
    <StrictMode>
      <Component />
    </StrictMode>,
    {
      ...options,
      formState: payload.formState,
    },
  );

  let taskId = 0;
  let commitedTaskId = 0;

  const hydrated: Hydrated = {
    startAsyncTask() {
      return ++taskId;
    },
    endAsyncTask(task) {
      const taskId = task as number;
      const canCommit = taskId >= commitedTaskId;
      if (canCommit) commitedTaskId = taskId;
      return canCommit;
    },
    get id() {
      return id;
    },
    root,
    setPayloadPromise(payload) {
      setPayloadPromise(payload);
    },
  };

  // Dev HMR: a server or client component change refetches
  // the flight payload for the current location instead of
  // reloading the document. Unchanged client components
  // keep their module identity (and state); changed ones
  // load at their new version.
  const hot = (import.meta as { hot?: { on(event: string, cb: () => boolean): void } }).hot;
  hot?.on("jundle:full-reload", () => {
    const task = hydrated.startAsyncTask();
    const payloadPromise = Promise.resolve(
      createFromFetch<Payload>(
        fetch(location.href, {
          cache: "no-cache",
          headers: { Accept: "text/x-component" },
        }),
      ),
    );
    payloadPromise.then(
      () => {
        if (hydrated.endAsyncTask(task)) {
          startTransition(() => setPayloadPromise(payloadPromise));
        }
      },
      () => location.reload(),
    );
    return true;
  });

  return hydrated;
}
