import {
  cloneElement,
  startTransition,
  StrictMode,
  use,
  useState,
} from "react";
import {
  hydrateRoot,
  type HydrationOptions,
  type Root,
} from "react-dom/client";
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
  layoutElement,
  ...options
}: Omit<HydrationOptions, "formState"> & {
  callServer?: CallServerFunction;
  layoutElement?: React.ReactElement;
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

  let initialPromise = Promise.resolve(
    createFromReadableStream<Payload>(rscStream),
  );
  function Component() {
    const [payloadPromise, setPayloadPromise_] = useState(initialPromise);
    setPayloadPromise = setPayloadPromise_;

    const payload = use(payloadPromise);
    return payload.root;
  }

  const payload = await initialPromise;

  const rootNode = layoutElement ? (
    cloneElement(layoutElement, {
      ...(layoutElement.props as any),
      children: <Component />,
    })
  ) : (
    <Component />
  );

  const root = hydrateRoot(document, <StrictMode>{rootNode}</StrictMode>, {
    ...options,
    formState: payload.formState,
  });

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

  return hydrated;
}
