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

        if (hydrated.endAsyncTask(task) && "root" in payload) {
          startTransition(() => setPayloadPromise(payloadPromise));
        }
        if ("redirect" in payload) {
          if (window.navigation) {
            window.navigation.navigate(payload.redirect.location);
          } else {
            location.href = payload.redirect.location;
          }
        }

        return payload.action;
      }),
  );

  let initialPromise = Promise.resolve(createFromReadableStream<Payload>(rscStream));
  function Component() {
    const [payloadPromise, setPayloadPromise_] = useState(initialPromise);
    setPayloadPromise = setPayloadPromise_;

    const payload = use(payloadPromise);
    if (!("root" in payload)) {
      throw new Error("Invalid render payload");
    }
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
      return taskId;
    },
    root,
    setPayloadPromise(payload) {
      setPayloadPromise(payload);
    },
  };

  return hydrated;
}
