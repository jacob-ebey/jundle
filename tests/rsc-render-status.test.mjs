// Regression test: renderLocation's status option must apply
// to the HTML document response, not only to text/x-component
// (flight) responses. A route rendering a not-found page with
// status 404 used to return 200 for a normal browser
// navigation; only flight requests got the 404.
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";

import { dev } from "../packages/jundle/dist/node/mod.js";
import { nodeRunner } from "../packages/jundle/dist/node/node-runner.js";
import { cjsToEsm } from "../packages/jundle/dist/node/plugins/cjs-to-esm.js";
import { react } from "../packages/jundle/dist/node/plugins/react.js";

test("renderLocation status applies to HTML and flight responses", async (t) => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "jundle-rsc-status-"));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  // Reuse the react template's installed dependencies
  // (@jundle/rsc, react, react-dom, ...) via symlink.
  fs.symlinkSync(
    new URL("../templates/react/node_modules", import.meta.url).pathname,
    path.join(root, "node_modules"),
    "dir",
  );
  const write = (file, contents) => {
    const dest = path.join(root, file);
    fs.mkdirSync(path.dirname(dest), { recursive: true });
    fs.writeFileSync(dest, contents);
  };
  write("package.json", '{"type":"module"}');
  write(
    "src/browser.tsx",
    '"use client-entry";\n' +
      'import "client-only";\n' +
      'import { hydrate } from "@jundle/rsc/hydrate";\n' +
      "hydrate();\n",
  );
  write(
    "src/server.tsx",
    'import "server-only";\n' +
      'import { renderLocation } from "@jundle/rsc";\n' +
      'import "./browser.tsx";\n' +
      "\n" +
      "export default {\n" +
      "  fetch(request) {\n" +
      "    return renderLocation(\n" +
      "      request,\n" +
      '      <html lang="en">\n' +
      "        <body>\n" +
      "          <h1>Not found</h1>\n" +
      "        </body>\n" +
      "      </html>,\n" +
      '      { status: 404, headers: { "x-render-status": "yes" } },\n' +
      "    );\n" +
      "  },\n" +
      "};\n",
  );

  const server = await dev(
    {
      root,
      clientBundle: "browser",
      serverBundle: "node",
      bundles: {
        browser: {
          graph: {
            resolution: {
              context: "react-client",
            },
          },
        },
        node: {
          entries: ["./src/server.tsx"],
          graph: {
            resolution: {
              conditions: ["react-server", "..."],
              context: "react-server",
            },
            environments: {
              "react-client": {
                context: "react-client",
              },
            },
          },
        },
      },
      plugins: [cjsToEsm(), react(), nodeRunner({ bundles: ["node"] })],
      configureServer(server) {
        return () => {
          server.use(async (request) => {
            return server.runners.node.fetch("./src/server.tsx", request);
          });
        };
      },
    },
    { port: 0 },
  );
  t.after(() => server.close());

  // HTML document path (normal browser navigation).
  const html = await fetch(`${server.url}/missing`, {
    headers: { accept: "text/html" },
  });
  assert.equal(html.status, 404, "HTML response carries the render status");
  assert.equal(html.headers.get("x-render-status"), "yes");
  assert.match(await html.text(), /Not found/);

  // Flight path (client navigation).
  const flight = await fetch(`${server.url}/missing`, {
    headers: { accept: "text/x-component" },
  });
  assert.equal(flight.status, 404, "flight response carries the render status");
  assert.equal(flight.headers.get("x-render-status"), "yes");
  await flight.text();
});
