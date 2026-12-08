import { Hydration, HydrationScript, NoHydration } from "@solidjs/web";
import type { JSX } from "@solidjs/web";

// The document shell is outside the hydrated app subtree:
// NoHydration keeps the shell out of the hydration id
// namespace and Hydration re-enters it for the app, so the
// ids the server allocates match the client's walk (which
// hydrates only #app).
export default function Document(props: { title: string; nonce: string; children: JSX.Element }) {
  return (
    <NoHydration>
      <html lang="en">
        <head>
          <meta charset="utf8" />
          <meta name="viewport" content="width=device-width, initial-scale=1.0" />
          <title>{props.title}</title>
          <HydrationScript nonce={props.nonce} />
        </head>
        <body>
          <div id="app">
            <Hydration>{props.children}</Hydration>
          </div>
        </body>
      </html>
    </NoHydration>
  );
}
