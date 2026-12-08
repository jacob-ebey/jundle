"use server-entry";

import { Counter } from "#components/counter.tsx";
import { countReducer } from "#components/counter.actions.ts";
import { SecondsPassed } from "#components/seconds-passed.tsx";

export function About() {
  return (
    <main className="m-6 font-mono">
      <title>About | Jundle Template</title>
      <h1 className="text-4xl font-bold tracking-tight">About Jundle</h1>
      <p>The multi-graph bundler</p>
      <Counter countReducer={countReducer} initialCount={0} />
      <a href="/" className="mt-4 inline-block underline">
        Return home&nbsp;
        <SecondsPassed />
      </a>
    </main>
  );
}
