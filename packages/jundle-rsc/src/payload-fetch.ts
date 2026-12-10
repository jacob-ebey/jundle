// Shared coordination for client payload fetches: user
// navigations and HMR refetches. Only one payload fetch
// runs at a time: starting a new one aborts the previous
// fetch's signal, so a superseded fetch cannot commit a
// stale payload after the newer one. That is the abort
// signal negotiation between user events and HMR events —
// without it, a navigation in flight and an HMR refetch
// started later would race, and the refetch (for the old
// location) would win by task order and overwrite the
// navigation's payload at the new URL.
//
// Dependency-free (fetch + AbortController only) so it can
// be unit-tested in Node; the router wraps its result in
// createFromFetch.

export type PayloadFetcher = {
  /** Fetch a payload, aborting any in-flight payload fetch first. */
  fetch(url: string | URL, init?: RequestInit): Promise<Response>;
  /** Abort the in-flight payload fetch, if any. */
  abort(): void;
};

export function createPayloadFetcher(fetchFn: typeof fetch = fetch): PayloadFetcher {
  let controller: AbortController | null = null;
  return {
    fetch(url, init) {
      controller?.abort();
      const next = new AbortController();
      controller = next;
      return fetchFn(url, { ...init, signal: next.signal });
    },
    abort() {
      controller?.abort();
      controller = null;
    },
  };
}
