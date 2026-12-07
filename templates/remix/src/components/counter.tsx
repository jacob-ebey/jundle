import { clientEntry, on, type Handle } from "remix/component";

// This component hydrates independently; the rest of the page
// stays static HTML.
export const Counter = clientEntry(
  import.meta.url,
  function Counter(handle: Handle<{ initialCount?: number }>) {
    let count = handle.props.initialCount ?? 0;

    return () => (
      <div class="counter -mx-4 mt-4 rounded-sm border border-dashed border-sky-400 p-4 [font-variant-numeric:tabular-nums]">
        <div>Count: {count}</div>
        <button
          type="button"
          class="rounded-xs bg-black px-2 py-0.5 text-sm text-white"
          mix={on("click", async () => {
            count -= 1;
            await handle.update();
          })}
        >
          Decrement
        </button>{" "}
        <button
          type="button"
          class="rounded-xs bg-black px-2 py-0.5 text-sm text-white"
          mix={on("click", async () => {
            count += 1;
            await handle.update();
          })}
        >
          Increment
        </button>
      </div>
    );
  },
);
