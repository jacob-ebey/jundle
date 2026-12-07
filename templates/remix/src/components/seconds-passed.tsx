import { clientEntry, type Handle } from "remix/component";

export const SecondsPassed = clientEntry(
  import.meta.url,
  function SecondsPassed(handle: Handle) {
    let seconds = 0;
    if (typeof window !== "undefined") {
      const interval = setInterval(() => {
        seconds += 1;
        void handle.update();
      }, 1000);
      handle.signal.addEventListener("abort", () => clearInterval(interval));
    }

    return () => <>({seconds}s)</>;
  },
);
