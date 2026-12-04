"use client";

import "client-only";
import { useActionState, useState } from "react";

import { greet } from "./actions.ts";
import { button, counter, name as nameClass } from "./counter.module.css";

export function Counter() {
  const [count, setCount] = useState(0);
  const [name, action] = useActionState(greet, undefined);
  return (
    <form action={action} className={counter}>
      <button
        type="submit"
        className={button}
        onClick={async () => {
          setCount(count + 1);
        }}
      >
        Count: {count}
      </button>
      <input type="hidden" name="name" value="World" />
      <p className={nameClass}>Name: {name}</p>
    </form>
  );
}
