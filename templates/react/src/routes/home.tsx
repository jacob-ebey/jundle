"use server-entry";

import { Counter } from "#components/counter.tsx";
import { countReducer } from "#components/counter.actions.ts";
import { Suspense } from "react";

export function Home() {
  return (
    <main className="m-6 font-mono">
      <title>Jundle Template</title>
      <h1 className="text-4xl font-bold tracking-tight">Jundle React</h1>
      <p>Hello world!</p>
      <Counter countReducer={countReducer} initialCount={0} />
      <a href="/about" className="mt-4 inline-block underline">
        About page
      </a>
      <hr className="my-4" />
      <Suspense fallback={<p>Loading...</p>}>
        <SlowContent />
      </Suspense>
    </main>
  );
}

async function SlowContent() {
  await new Promise((r) => setTimeout(r, 2000));
  return <p>This was delayed by 2 seconds.</p>;
}
