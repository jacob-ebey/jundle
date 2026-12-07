import { Suspense } from "react";
import { ErrorBoundary } from "@jundle/rsc/error-boundary";

import favicon from "./favicon.png" with { type: "url", bundle: "browser" };

export function Document({ children }: { children?: React.ReactNode }) {
  return (
    <html lang="en">
      <head>
        <meta charSet="utf8" />
        <meta name="viewport" content="width=device-width, initial-scale=1.0" />
        <link rel="icon" type="image/png" sizes="32x32" href={favicon} />
      </head>
      <body className="font-mono">
        <ErrorBoundary fallback={<DocumentError />}>
          <Suspense>{children}</Suspense>
        </ErrorBoundary>
      </body>
    </html>
  );
}

function DocumentError() {
  return (
    <main className="m-6">
      <title>Oops | Jundle Template</title>
      <h1 className="text-4xl font-bold tracking-tight">Oops</h1>
      <p>
        Something went wrong.{" "}
        <a className="underline" href="">
          Try Reloading
        </a>
      </p>
    </main>
  );
}
