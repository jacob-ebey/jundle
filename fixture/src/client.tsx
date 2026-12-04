"use client";

import "client-only";
import { useActionState, useState } from "react";

import { greet } from "./actions.ts";

export function Counter() {
  const [count, setCount] = useState(0);
  const [name, action] = useActionState(greet, undefined);
  return (
    <form action={action}>
      <button
        type="submit"
        onClick={async () => {
          setCount(count + 1);
        }}
      >
        Count: {count}
      </button>
      <input type="hidden" name="name" value="World" />
      <p>Name: {name}</p>
    </form>
  );
}
