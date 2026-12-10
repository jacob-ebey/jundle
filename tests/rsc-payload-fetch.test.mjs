// Unit tests for the shared payload-fetch coordinator
// (packages/jundle-rsc/src/payload-fetch.ts): the abort
// signal negotiation between user navigations and HMR
// refetches. Only one payload fetch runs at a time; a new
// one aborts the previous one.
import test from "node:test";
import assert from "node:assert/strict";

import { createPayloadFetcher } from "../packages/jundle-rsc/dist/payload-fetch.js";

// A fake fetch that only settles when told to, and rejects
// with an AbortError when its signal fires, like the real
// fetch. Each call returns a handle to settle it.
function fakeFetch() {
  const calls = [];
  const fetchFn = (url, init) => {
    const signal = init?.signal;
    let resolvePromise;
    let rejectPromise;
    const promise = new Promise((resolve, reject) => {
      resolvePromise = resolve;
      rejectPromise = reject;
    });
    // An aborted fetch rejects while nobody may be awaiting
    // it yet; don't let that surface as an unhandled
    // rejection in the test process.
    promise.catch(() => {});
    const call = {
      url: String(url),
      signal,
      promise,
      resolve: resolvePromise,
      reject: rejectPromise,
    };
    calls.push(call);
    if (signal) {
      if (signal.aborted) {
        rejectPromise(new DOMException("aborted", "AbortError"));
      } else {
        signal.addEventListener(
          "abort",
          () => rejectPromise(new DOMException("aborted", "AbortError")),
          { once: true },
        );
      }
    }
    return promise;
  };
  return { fetch: fetchFn, calls };
}

test("a second payload fetch aborts the first", async () => {
  const { fetch, calls } = fakeFetch();
  const fetcher = createPayloadFetcher(fetch);
  const first = fetcher.fetch("https://example.com/a");
  const second = fetcher.fetch("https://example.com/b");
  assert.equal(calls.length, 2);
  assert.equal(calls[0].signal.aborted, true);
  assert.equal(calls[1].signal.aborted, false);
  await assert.rejects(first, (error) => error.name === "AbortError");
  // The second fetch is unaffected and settles normally.
  calls[1].resolve("b");
  assert.equal(await second, "b");
});

test("a completed fetch still settles after a later fetch starts", async () => {
  const { fetch, calls } = fakeFetch();
  const fetcher = createPayloadFetcher(fetch);
  const first = fetcher.fetch("https://example.com/a");
  calls[0].resolve("a");
  const second = fetcher.fetch("https://example.com/b");
  // The first fetch already settled, so aborting its signal
  // (from starting the second) does not change its outcome.
  assert.equal(await first, "a");
  calls[1].resolve("b");
  assert.equal(await second, "b");
});

test("abort() aborts the in-flight fetch and a later fetch still works", async () => {
  const { fetch, calls } = fakeFetch();
  const fetcher = createPayloadFetcher(fetch);
  const first = fetcher.fetch("https://example.com/a");
  fetcher.abort();
  assert.equal(calls[0].signal.aborted, true);
  await assert.rejects(first, (error) => error.name === "AbortError");
  const second = fetcher.fetch("https://example.com/b");
  assert.equal(calls[1].signal.aborted, false);
  calls[1].resolve("b");
  assert.equal(await second, "b");
});

test("each fetch gets its own signal", () => {
  const { fetch, calls } = fakeFetch();
  const fetcher = createPayloadFetcher(fetch);
  fetcher.fetch("https://example.com/a");
  fetcher.fetch("https://example.com/b");
  assert.notEqual(calls[0].signal, calls[1].signal);
});
