import { Counter } from "../components/counter.tsx";
import { Document } from "../components/document.tsx";
import { SecondsPassed } from "../components/seconds-passed.tsx";

export function AboutPage() {
  return () => (
    <Document title="About | Jundle Template">
      <main class="m-6 font-mono">
        <h1 class="text-4xl font-bold tracking-tight">About Jundle</h1>
        <p>The multi-graph bundler</p>
        <Counter initialCount={0} />
        <a href="/" class="mt-4 inline-block underline">
          Return home&nbsp;
          <SecondsPassed />
        </a>
      </main>
    </Document>
  );
}
