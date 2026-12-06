"use server-entry";

import { Counter } from "#components/counter";
import { Document } from "#components/document";

export function Home() {
  return (
    <Document>
      <main className="m-6">
        <div>
          <title>Jundle Template</title>
          <h1 className="text-4xl font-bold tracking-tight">Jundle React</h1>
          <p>Hello world!</p>
          <Counter />
          <a href="/about" className="mt-4 inline-block underline">
            About page
          </a>
        </div>
      </main>
    </Document>
  );
}
