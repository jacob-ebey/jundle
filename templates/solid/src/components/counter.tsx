import { createSignal } from "solid-js";

export default function Counter(props: { initialCount?: number }) {
  const [count, setCount] = createSignal(props.initialCount ?? 0);
  return (
    <div class="counter -mx-4 mt-4 rounded-sm border border-dashed border-sky-400 p-4 [font-variant-numeric:tabular-nums]">
      <div>Count: {count()}</div>
      <button
        type="button"
        class="rounded-xs bg-black px-2 py-0.5 text-sm text-white"
        onClick={() => setCount(count() - 1)}
      >
        Decrement
      </button>{" "}
      <button
        type="button"
        class="rounded-xs bg-black px-2 py-0.5 text-sm text-white"
        onClick={() => setCount(count() + 1)}
      >
        Increment
      </button>
    </div>
  );
}
