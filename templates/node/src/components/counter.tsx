"use client";
import "client-only";

import { startTransition, useActionState, useOptimistic } from "react";

import { parseCounterForm } from "./counter.shared.ts";

export const Counter = ({
  countReducer,
  initialCount,
}: {
  countReducer: (count: number, formData: FormData) => Promise<number> | number;
  initialCount: number;
}) => {
  const [count_, action, pending] = useActionState(countReducer, initialCount);
  const [count, setOptimisticCount] = useOptimistic(count_);

  const handleOptimistic = (event: React.SubmitEvent) => {
    startTransition(() => {
      const parsed = parseCounterForm(new FormData(event.target));
      setOptimisticCount(parsed.intent === "decrement" ? count - 1 : count + 1);
    });
  };

  return (
    <form
      action={action}
      onSubmit={handleOptimistic}
      className="border-blue-400 -mx-4 mt-4 rounded-sm border border-dashed p-4"
    >
      <div>
        Count: {count}
        {pending ? " (pending)" : ""}
      </div>
      <button
        type="submit"
        className="rounded-xs bg-black px-2 py-0.5 text-sm text-white"
      >
        Increment
      </button>
    </form>
  );
};
