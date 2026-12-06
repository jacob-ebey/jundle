import { startTransition } from "react";
import { useErrorBoundary } from "react-error-boundary";

import { Document } from "./document.tsx";

export function DocumentErrorBoundary() {
  const { resetBoundary } = useErrorBoundary();

  return (
    <Document>
      <main className="m-6">
        <title>Oops | Jundle Template</title>
        <h1 className="text-4xl font-bold tracking-tight">Oops</h1>
        <p>
          Something went wrong.{" "}
          <a
            className="underline"
            href=""
            onClick={() => {
              startTransition(resetBoundary);
            }}
          >
            Try Reloading
          </a>
        </p>
      </main>
    </Document>
  );
}
