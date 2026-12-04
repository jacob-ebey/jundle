"use server-entry";

import { Counter } from "./client.tsx";
import message from "./message.txt" with { type: "text" };
import site from "./site.json" with { type: "json" };
import "./styles.css";

export function Page() {
  return (
    <html lang="en">
      <head>
        <title>{site.title}</title>
      </head>
      <body>
        <h1>{site.heading}</h1>
        <Counter />
        <p>{message.trim()}</p>
      </body>
    </html>
  );
}
