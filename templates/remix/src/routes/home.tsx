import { Counter } from "../components/counter.tsx";
import { Document } from "../components/document.tsx";

export function HomePage() {
  return () => (
    <Document title="Jundle Template">
      <main class="m-6 font-mono">
        <h1 class="text-4xl font-bold tracking-tight">Jundle Remix</h1>
        <p>Hello world!</p>
        <Counter initialCount={0} />
        <a href="/about" class="mt-4 inline-block underline">
          About page
        </a>
      </main>
    </Document>
  );
}
