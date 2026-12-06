"use client";

import { Suspense } from "react";

export function Document({ children }: { children?: React.ReactNode }) {
  return (
    <html lang="en">
      <head>
        <meta charSet="utf8" />
        <meta name="viewport" content="width=device-width, initial-scale=1.0" />
      </head>
      <body className="font-mono">
        <Suspense>{children}</Suspense>
      </body>
    </html>
  );
}
