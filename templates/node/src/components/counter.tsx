"use client";
import "client-only";

import { ErrorBoundary } from "@jundle/rsc/error-boundary";
import { startTransition, useActionState, useOptimistic } from "react";

import { parseCounterForm } from "./counter.shared.ts";

type CounterProps = {
  countReducer: (count: number, formData: FormData) => Promise<number> | number;
  initialCount: number;
};

export function Counter({ countReducer, initialCount }: CounterProps) {
  return (
    <ErrorBoundary
      resetKeys={[location]}
      fallback={<p>Oops, did the counter go above 6?</p>}
    >
      <CounterImp countReducer={countReducer} initialCount={initialCount} />
    </ErrorBoundary>
  );
}

function CounterImp({ countReducer, initialCount }: CounterProps) {
  const [count_, action, pending] = useActionState(countReducer, initialCount);
  const [count, setOptimisticCount] = useOptimistic(count_);

  const handleSubmit = (event: React.SubmitEvent) => {
    startTransition(() => {
      const parsed = parseCounterForm(
        new FormData(event.target, event.submitter),
      );
      setOptimisticCount(parsed.intent === "decrement" ? count - 1 : count + 1);
    });
  };

  return (
    <form
      action={action}
      onSubmit={handleSubmit}
      className="border-blue-400 -mx-4 mt-4 rounded-sm border border-dashed p-4"
    >
      <div>
        Count: {count}
        {pending ? " (pending)" : ""}
      </div>
      <button
        type="submit"
        name="intent"
        value="decrement"
        className="rounded-xs bg-black px-2 py-0.5 text-sm text-white"
      >
        Decrement
      </button>
      &nbsp;
      <button
        type="submit"
        name="intent"
        value="increment"
        className="rounded-xs bg-black px-2 py-0.5 text-sm text-white"
      >
        Increment
      </button>
    </form>
  );
}
