import { HydrationScript } from "@solidjs/web";
import type { JSX } from "@solidjs/web";

export default function Document(props: {
  title: string;
  nonce: string;
  children: JSX.Element;
}) {
  return (
    <html lang="en">
      <head>
        <meta charset="utf8" />
        <meta name="viewport" content="width=device-width, initial-scale=1.0" />
        <title>{props.title}</title>
        <HydrationScript nonce={props.nonce} />
      </head>
      <body>
        <div id="app">{props.children}</div>
      </body>
    </html>
  );
}
