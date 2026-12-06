"use server-entry";

import { Counter } from "#components/counter";
import { Document } from "#components/document";

export function About() {
  return (
    <Document>
      <main className="m-6">
        <div>
          <title>About | Jundle Template</title>
          <h1 className="text-4xl font-bold tracking-tight">About Jundle</h1>
          <p>The multi-graph bundler</p>
          <Counter />
          <a href="/" className="mt-4 inline-block underline">
            Return home
          </a>
        </div>
      </main>
    </Document>
  );
}
