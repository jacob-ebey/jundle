"use server-entry";

import { Counter } from "./client.tsx";
import "./styles.css";

export function Page() {
  return (
    <html lang="en">
      <head>
        <title>Hello, World!</title>
      </head>
      <body>
        <h1>Hello, World!</h1>
        <Counter />
      </body>
    </html>
  );
}
