"use server-entry";

import { Counter } from "#components/counter.tsx";
import { countReducer } from "#components/counter.actions.ts";
import { Document } from "#components/document.tsx";

export function About() {
  return (
    <Document>
      <main className="m-6">
        <title>About | Jundle Template</title>
        <h1 className="text-4xl font-bold tracking-tight">About Jundle</h1>
        <p>The multi-graph bundler</p>
        <Counter countReducer={countReducer} initialCount={0} />
        <a href="/" className="mt-4 inline-block underline">
          Return home
        </a>
      </main>
    </Document>
  );
}
