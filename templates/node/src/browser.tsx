"use client-entry";

import "client-only";
import { startTransition, use, useState } from "react";
import { hydrateRoot } from "react-dom/client";
import {
  createFromFetch,
  createFromReadableStream,
  createTemporaryReferenceSet,
  encodeReply,
  setCallServer,
} from "react-server-dom-jundle/client";
import { rscStream } from "rsc-html-stream/client";

import type { Payload } from "./framework/rsc.tsx";

let setPayloadPromise: (payloadPromise: Promise<Payload>) => void;

setCallServer(async (id, args) => {
  const temporaryReferences = createTemporaryReferenceSet();
  const body = await encodeReply(args, { temporaryReferences });
  const payloadPromise = Promise.resolve(
    createFromFetch<Payload>(
      fetch(location.href, {
        body,
        headers: {
          Accept: "text/x-component",
          "X-Action-Id": id,
        },
        method: "post",
      }),
      { temporaryReferences },
    ),
  );
  startTransition(() => {
    setPayloadPromise(payloadPromise);
  });

  const payload = await payloadPromise;
  return payload.action;
});

let initialPromise = Promise.resolve(createFromReadableStream<Payload>(rscStream));
function Component() {
  const [payloadPromise, setPayloadPromise_] = useState(initialPromise);
  setPayloadPromise = setPayloadPromise_;

  const payload = use(payloadPromise);
  return payload.root;
}

initialPromise.then((payload) => {
  hydrateRoot(document, <Component />, { formState: payload.formState });
});
