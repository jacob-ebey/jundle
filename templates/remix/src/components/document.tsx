import { getAssets } from "@jundle/remix/server";
import type { Handle, RemixNode } from "remix/component";

export function Document(
  handle: Handle<{ title: string; children?: RemixNode }>,
) {
  return () => {
    const { title, children } = handle.props;
    const assets = getAssets();
    return (
      <html lang="en">
        <head>
          <meta charSet="utf-8" />
          <meta name="viewport" content="width=device-width, initial-scale=1" />
          <title>{title}</title>
          {assets.styles.map((href) => (
            <link key={href} rel="stylesheet" href={href} />
          ))}
          {assets.preloads.map((href) => (
            <link key={href} rel="modulepreload" href={href} />
          ))}
          {assets.scripts.map((src) => (
            <script key={src} type="module" src={src}></script>
          ))}
        </head>
        <body>{children}</body>
      </html>
    );
  };
}
