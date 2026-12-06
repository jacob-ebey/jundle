"use server-entry";

import { Counter } from "#components/counter.tsx";
import { countReducer } from "#components/counter.actions.ts";
import { Document } from "#components/document.tsx";

export async function Home() {
  return (
    <Document>
      <main className="m-6">
        <title>Jundle Template</title>
        <h1 className="text-4xl font-bold tracking-tight">Jundle React</h1>
        <p>Hello world!</p>
        <Counter countReducer={countReducer} initialCount={0} />
        <a href="/about" className="mt-4 inline-block underline">
          About page
        </a>
      </main>
    </Document>
  );
}
