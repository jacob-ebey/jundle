"use client";
import "client-only";

import { ErrorBoundary } from "#framework/error-boundary.tsx";
import { startTransition, useActionState, useOptimistic } from "react";

import { parseCounterForm } from "./counter.shared.ts";

type CounterProps = {
  countReducer: (count: number, formData: FormData) => Promise<number> | number;
  initialCount: number;
};

export function Counter({ countReducer, initialCount }: CounterProps) {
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
    <div className="border-blue-400 -mx-4 mt-4 rounded-sm border border-dashed p-4">
      <ErrorBoundary
        fallback={
          <CounterForm
            action={action}
            count={count}
            onSubmit={handleSubmit}
            pending={pending}
          />
        }
      >
        <CounterForm
          action={action}
          count={count}
          onSubmit={handleSubmit}
          pending={pending}
        />
      </ErrorBoundary>
    </div>
  );
}

function CounterForm({
  action,
  count,
  onSubmit,
  pending,
}: {
  action: (formData: FormData) => void;
  count: number;
  onSubmit: React.SubmitEventHandler<HTMLFormElement>;
  pending: boolean;
}) {
  return (
    <form action={action} onSubmit={onSubmit}>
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
