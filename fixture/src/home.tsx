"use server-entry";

import { Counter } from "./client.tsx";
import message from "./message.txt" with { type: "text" };
import site from "./site.json" with { type: "json" };

export function Home() {
  return (
    <html lang="en">
      <head>
        <title>{site.title}</title>
      </head>
      <body>
        <nav>
          <ul>
            <li>
              <a href="/">Home</a>
            </li>
            <li>
              <a href="/about">About</a>
            </li>
          </ul>
        </nav>
        <h1>{site.heading}</h1>
        <Counter />
        <p>{message.trim()}</p>
      </body>
    </html>
  );
}
