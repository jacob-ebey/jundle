import Counter from "../components/counter.tsx";

export default function Home() {
  return (
    <main class="m-6 font-mono">
      <h1 class="text-4xl font-bold tracking-tight">Jundle Solid</h1>
      <p>Hello world!</p>
      <Counter initialCount={0} />
      <a href="/about" class="mt-4 inline-block underline">
        About page
      </a>
    </main>
  );
}
