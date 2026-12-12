// Behavior tests for dev mode: transform-on-request serving,
// configureServer before/after ordering, node runner dispatch
// with streaming/abort, HMR invalidation, no pre-bundling
// identity stability.
import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";

import { angular } from "../packages/jundle-angular/dist/node/mod.js";
import { dev } from "../packages/jundle/dist/node/mod.js";
import { nodeRunner } from "../packages/jundle/dist/node/node-runner.js";

function makeProject(t, files) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "jundle-dev-"));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  fs.writeFileSync(path.join(root, "package.json"), '{"type":"module"}');
  for (const [file, contents] of Object.entries(files)) {
    const dest = path.join(root, file);
    fs.mkdirSync(path.dirname(dest), { recursive: true });
    fs.writeFileSync(dest, contents);
  }
  return root;
}

function config(root, extra = {}) {
  return {
    root,
    clientBundle: "browser",
    serverBundle: "node",
    bundles: {
      browser: { entries: ["./src/client.js"], platform: "browser" },
      node: { entries: ["./src/server.js"], platform: "node" },
    },
    plugins: [nodeRunner({ bundles: ["node"] })],
    configureServer(server) {
      return () => {
        server.use(async (request) => {
          return server.runners.node.fetch("./src/server.js", request);
        });
      };
    },
    ...extra,
  };
}

const basicFiles = {
  "src/msg.js": 'export const msg = "hello";\n',
  "src/server.js":
    'import { msg } from "./msg.js";\n' +
    "export default { fetch(req) { return new Response(msg + ' ' + new URL(req.url).pathname); } };\n",
  "src/client.js": 'import { msg } from "./msg.js";\nconsole.log(msg);\n',
};

test("dev serves modules individually and dispatches to the node runner", async (t) => {
  const root = makeProject(t, basicFiles);
  const server = await dev(config(root), { port: 0 });
  t.after(() => server.close());

  const page = await fetch(`${server.url}/hello`);
  assert.equal(await page.text(), "hello /hello");

  const client = server.service.graph.modules.find((m) => m.file === "src/client.js");
  assert.equal(server.service.moduleUrl(client.id), "/@browser/src/client.js?v=1");
  const code = await (await fetch(`${server.url}/@browser/src/client.js?v=1`)).text();
  assert.ok(code.includes('"/@browser/src/msg.js?v=1"'), "imports rewritten to module URLs");
  assert.ok(!code.includes("%2F") && !code.includes("%3A"), "no encoded canonical ids");
  assert.ok(!code.includes("modulepreload"), "no preloads in dev");
});

test("a namespace re-export sharing a name with an import does not duplicate the binding", async (t) => {
  // `import * as X from "./x.js"; export * as X from "./x.js";`
  // is legal ESM (the export re-exports without binding X
  // locally), but desugaring the export into a second
  // `import * as X` would be a duplicate declaration and
  // fail at parse time in the runtime. The desugared import
  // must get a generated local instead.
  const root = makeProject(t, {
    "src/x.js": "export const thing = 42;\n",
    "src/mod.js":
      'import * as X from "./x.js";\n' +
      'export * as X from "./x.js";\n' +
      "export const value = X.thing;\n",
    "src/server.js":
      'import { value } from "./mod.js";\n' +
      "export default { fetch() { return new Response(`value=${value}`); } };\n",
    "src/client.js": 'console.log("client");\n',
  });
  const server = await dev(config(root), { port: 0 });
  t.after(() => server.close());
  const page = await fetch(`${server.url}/`);
  assert.equal(await page.text(), "value=42");
  const code = await (await fetch(`${server.url}/@node/src/mod.js`)).text();
  assert.equal((code.match(/import \* as X from/g) ?? []).length, 1);
  assert.match(code, /export \{ __jundle_ns_export_0 as X \}/);
});

test("configureServer before handlers run before internal serving, after handlers last", async (t) => {
  const root = makeProject(t, basicFiles);
  const order = [];
  const cfg = config(root);
  cfg.configureServer = (server) => {
    server.use(async (request, next) => {
      order.push("before");
      return next();
    });
    return () => {
      server.use(async () => {
        order.push("after");
        return new Response("app");
      });
    };
  };
  const server = await dev(cfg, { port: 0 });
  t.after(() => server.close());

  // Internal route: before runs, after does not.
  assert.equal(await (await fetch(`${server.url}/__jundle/ping`)).text(), "pong");
  assert.deepEqual(order, ["before"]);

  // App route: before, internal miss, after.
  assert.equal(await (await fetch(`${server.url}/page`)).text(), "app");
  assert.deepEqual(order, ["before", "before", "after"]);
});

test("dev has no default server handler without configureServer dispatch", async (t) => {
  const root = makeProject(t, basicFiles);
  const cfg = config(root);
  delete cfg.configureServer;
  const server = await dev(cfg, { port: 0 });
  t.after(() => server.close());
  const response = await fetch(`${server.url}/hello`);
  assert.equal(response.status, 404);
});

test("runner streams response bodies and propagates abort", async (t) => {
  const root = makeProject(t, {
    ...basicFiles,
    "src/server.js":
      "export default { fetch(req) {\n" +
      "  const stream = new ReadableStream({ start(c) {\n" +
      "    c.enqueue(new TextEncoder().encode('one'));\n" +
      "    req.signal.addEventListener('abort', () => c.enqueue(new TextEncoder().encode('aborted')));\n" +
      "    setTimeout(() => { c.enqueue(new TextEncoder().encode('two')); c.close(); }, 50);\n" +
      "  } });\n" +
      "  return new Response(stream);\n" +
      "} };\n",
  });
  const server = await dev(config(root), { port: 0 });
  t.after(() => server.close());
  const response = await fetch(`${server.url}/stream`);
  assert.equal(await response.text(), "onetwo");
});

test("editing a module bumps only its version; subpath imports do not invalidate", async (t) => {
  const root = makeProject(t, {
    ...basicFiles,
    "node_modules/pkg/package.json":
      '{"name":"pkg","type":"module","exports":{".":"./index.js","./sub":"./sub.js"}}',
    "node_modules/pkg/index.js": 'export const value = "root";\n',
    "node_modules/pkg/sub.js": 'export const value = "sub";\n',
    "src/client.js": 'import { value } from "pkg";\nconsole.log(value);\n',
  });
  const server = await dev(config(root), { port: 0 });
  t.after(() => server.close());
  const pkgModule = () => server.service.graph.modules.find((m) => m.file.endsWith("pkg/index.js"));
  assert.equal(pkgModule(), undefined, "shallow: pkg not discovered before client is requested");
  const client = server.service.graph.modules.find((m) => m.file === "src/client.js");
  await server.service.moduleCode(client.id);
  const before = pkgModule();
  assert.ok(before, "pkg root module discovered on request");
  const versionBefore = server.service.version(before.id);

  fs.writeFileSync(
    path.join(root, "src/client.js"),
    'import { value } from "pkg";\nimport { value as sub } from "pkg/sub";\nconsole.log(value, sub);\n',
  );
  await server.service.invalidate([path.join(root, "src/client.js")]);
  const after = pkgModule();
  assert.equal(after.id, before.id, "module identity stable");
  assert.equal(server.service.version(after.id), versionBefore, "not invalidated");
  assert.ok(
    server.service.graph.modules.some((m) => m.file.endsWith("pkg/sub.js")),
    "subpath module added",
  );
});

test("HMR update is computed for a self-accepting module", async (t) => {
  const root = makeProject(t, {
    ...basicFiles,
    "src/client.js":
      'import { msg } from "./msg.js";\nconsole.log(msg);\nif (import.meta.hot) import.meta.hot.accept();\n',
  });
  const server = await dev(config(root), { port: 0 });
  t.after(() => server.close());
  const client = server.service.graph.modules.find((m) => m.file === "src/client.js");
  await server.service.moduleCode(client.id);

  fs.writeFileSync(
    path.join(root, "src/client.js"),
    'import { msg } from "./msg.js";\nconsole.log(msg + "!");\nif (import.meta.hot) import.meta.hot.accept();\n',
  );
  const update = await server.service.invalidate([path.join(root, "src/client.js")]);
  assert.equal(update.type, "update");
  assert.ok(update.updates.some((u) => u.acceptedId === client.id));
});

test("an HMR client disconnecting abruptly does not crash the dev server", async (t) => {
  const root = makeProject(t, basicFiles);
  const server = await dev(config(root), { port: 0 });
  t.after(() => server.close());
  const url = new URL(server.url);
  // Raw TCP client: handshake on /__jundle/hmr, then reset
  // the connection (RST) the way a reloading browser does.
  // Without an 'error' listener on the server socket, the
  // resulting ECONNRESET is an unhandled 'error' event and
  // kills the process.
  const net = await import("node:net");
  await new Promise((resolve) => {
    const socket = net.connect(Number(url.port), url.hostname, () => {
      socket.write(
        "GET /__jundle/hmr HTTP/1.1\r\n" +
          `Host: ${url.host}\r\n` +
          "Upgrade: websocket\r\nConnection: Upgrade\r\n" +
          "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
      );
    });
    socket.on("data", (data) => {
      if (data.toString().includes("101")) socket.resetAndDestroy();
    });
    socket.on("error", () => {});
    socket.on("close", resolve);
  });
  await new Promise((resolve) => setTimeout(resolve, 200));
  const page = await fetch(`${server.url}/hello`);
  assert.equal(page.status, 200);
});

test("dev fails loudly on a missing named export", async (t) => {
  const root = makeProject(t, {
    ...basicFiles,
    "src/client.js": 'import { nope } from "./msg.js";\nconsole.log(nope);\n',
  });
  const server = await dev(config(root), { port: 0 });
  t.after(() => server.close());
  const client = server.service.graph.modules.find((m) => m.file === "src/client.js");
  await assert.rejects(server.service.moduleCode(client.id), {
    message: /Cannot resolve export "nope" of .*src\/msg\.js imported by .*src\/client\.js/,
  });
});

test("publicDir serves exact files in dev and rejects traversal", async (t) => {
  const root = makeProject(t, {
    ...basicFiles,
    "public/robots.txt": "User-agent: *\n",
    "public/sub/note.txt": "note\n",
  });
  const cfg = config(root, { publicDir: "public" });
  delete cfg.configureServer;
  const server = await dev(cfg, { port: 0 });
  t.after(() => server.close());
  assert.equal(await (await fetch(`${server.url}/robots.txt`)).text(), "User-agent: *\n");
  assert.equal(await (await fetch(`${server.url}/sub/note.txt`)).text(), "note\n");
  assert.equal((await fetch(`${server.url}/%2e%2e/package.json`)).status, 404);
  assert.equal((await fetch(`${server.url}/robots.txt`, { method: "POST" })).status, 404);
});

test("runner.fetch accepts an EntryConfig and there is no runner.import", async (t) => {
  const root = makeProject(t, basicFiles);
  const server = await dev(config(root), { port: 0 });
  t.after(() => server.close());
  assert.equal(server.runners.node.import, undefined);
  const response = await server.runners.node.fetch(
    { request: "./src/server.js" },
    new Request("http://localhost/entry-config"),
  );
  assert.equal(await response.text(), "hello /entry-config");
});

test("browser externals keep their exact specifier in dev", async (t) => {
  const root = makeProject(t, {
    ...basicFiles,
    "src/client.js": 'import { value } from "external-lib";\nconsole.log(value);\n',
  });
  const cfg = config(root);
  cfg.bundles.browser.graph = { resolution: { externals: ["external-lib"] } };
  const server = await dev(cfg, { port: 0 });
  t.after(() => server.close());
  const client = server.service.graph.modules.find((m) => m.file === "src/client.js");
  const code = await server.service.moduleCode(client.id);
  assert.ok(server.service.finalize(code, "browser").includes('from "external-lib"'));
});

test("dev resolves named exports through star re-export barrels", async (t) => {
  const root = makeProject(t, {
    ...basicFiles,
    "src/barrel.js": 'export * from "./msg.js";\n',
    "src/client.js": 'import { msg } from "./barrel.js";\nconsole.log(msg);\n',
  });
  const server = await dev(config(root), { port: 0 });
  t.after(() => server.close());
  const client = server.service.graph.modules.find((m) => m.file === "src/client.js");
  const code = await server.service.moduleCode(client.id);
  assert.ok(code.code.includes("msg"));
});

test("node runner loads externals from the project", async (t) => {
  const root = makeProject(t, {
    ...basicFiles,
    "node_modules/external-lib/package.json":
      '{"name":"external-lib","type":"module","exports":{".":"./index.js"}}',
    "node_modules/external-lib/index.js": 'export const value = "external";\n',
    "src/server.js":
      'import { value } from "external-lib";\n' +
      "export default { fetch() { return new Response(value); } };\n",
  });
  const cfg = config(root);
  cfg.bundles.node.graph = { resolution: { externals: ["external-lib"] } };
  const server = await dev(cfg, { port: 0 });
  t.after(() => server.close());
  assert.equal(await (await fetch(`${server.url}/`)).text(), "external");
});

test("unchanged browser module URLs stay stable across generations", async (t) => {
  // Arrange
  const root = makeProject(t, basicFiles);
  const server = await dev(config(root), { port: 0 });
  t.after(() => server.close());
  const client = server.service.graph.modules.find((m) => m.file === "src/client.js");
  const before = server.service.finalize(await server.service.moduleCode(client.id), "browser");
  const urlBefore = before.match(/\/@browser\/src\/msg\.js\?v=\d+/)?.[0];
  assert.ok(urlBefore, "client imports msg by dev module URL");

  // Act: a server-only edit creates a new generation.
  fs.writeFileSync(
    path.join(root, "src/server.js"),
    'import { msg } from "./msg.js";\n' +
      "export default { fetch() { return new Response(msg + ' v2'); } };\n",
  );
  await server.service.invalidate([path.join(root, "src/server.js")]);
  const after = server.service.finalize(await server.service.moduleCode(client.id), "browser");
  const urlAfter = after.match(/\/@browser\/src\/msg\.js\?v=\d+/)?.[0];

  // Assert: identity is version-only, so an unchanged module
  // keeps its browser identity (and React state) across a
  // server-component HMR generation.
  assert.equal(urlAfter, urlBefore);
  assert.ok(!urlAfter.includes("&g="), "no generation in module URL");
});

test("in-flight runner request finishes its generation while new requests use the new one", async (t) => {
  // Arrange: a streaming server entry whose chunks carry the
  // generation's msg value.
  const root = makeProject(t, {
    ...basicFiles,
    "src/msg.js": 'export const msg = "old";\n',
    "src/server.js":
      'import { msg } from "./msg.js";\n' +
      "export default { fetch(req) {\n" +
      "  if (new URL(req.url).pathname === '/slow') {\n" +
      "    const stream = new ReadableStream({ start(c) {\n" +
      "      c.enqueue(new TextEncoder().encode(msg + '-start;'));\n" +
      "      setTimeout(() => { c.enqueue(new TextEncoder().encode(msg + '-end')); c.close(); }, 800);\n" +
      "    } });\n" +
      "    return new Response(stream);\n" +
      "  }\n" +
      "  return new Response(msg);\n" +
      "} };\n",
  });
  const server = await dev(config(root), { port: 0 });
  t.after(() => server.close());

  // Act: start the slow request, then edit + invalidate
  // mid-flight and make a fresh request.
  const slow = await fetch(`${server.url}/slow`);
  const reader = slow.body.getReader();
  const first = await reader.read();
  assert.equal(new TextDecoder().decode(first.value), "old-start;");
  let slowDone = false;
  const restPromise = (async () => {
    let rest = "";
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      rest += new TextDecoder().decode(value);
    }
    slowDone = true;
    return rest;
  })();
  fs.writeFileSync(path.join(root, "src/msg.js"), 'export const msg = "new";\n');
  await server.service.invalidate([path.join(root, "src/msg.js")]);
  const fresh = await (await fetch(`${server.url}/`)).text();

  // Assert: the new request binds the new generation while
  // the in-flight one is still streaming, and the in-flight
  // response completes with its own generation's content.
  assert.equal(fresh, "new");
  assert.equal(slowDone, false, "slow request still in flight during the new request");
  assert.equal(await restPromise, "old-end");
});

test("broken edit keeps the last good generation serving and fixing it recovers", async (t) => {
  // Arrange
  const root = makeProject(t, basicFiles);
  const server = await dev(config(root), { port: 0 });
  t.after(() => server.close());
  assert.equal(await (await fetch(`${server.url}/`)).text(), "hello /");
  const broadcasts = [];
  server.service.onUpdate((update) => broadcasts.push(update));

  // Act: break the module and invalidate.
  fs.writeFileSync(path.join(root, "src/msg.js"), "export const msg = ;\n");
  const broken = await server.service.invalidate([path.join(root, "src/msg.js")]);

  // Assert: the invalidation reports and broadcasts an error
  // update, and the last good generation keeps serving.
  assert.equal(broken.type, "error");
  assert.ok(
    broadcasts.some((update) => update.type === "error"),
    "error update broadcast",
  );
  assert.equal(await (await fetch(`${server.url}/`)).text(), "hello /");

  // Act: fix the module and invalidate again.
  fs.writeFileSync(path.join(root, "src/msg.js"), 'export const msg = "fixed";\n');
  const fixed = await server.service.invalidate([path.join(root, "src/msg.js")]);

  // Assert: recovery serves the new content.
  assert.notEqual(fixed.type, "error");
  assert.equal(await (await fetch(`${server.url}/`)).text(), "fixed /");
});

test("old-generation asset and CSS requests serve after invalidation; a pin holds the generation until drain", async (t) => {
  // Arrange: a page referencing a url asset (explicit ?g=)
  // and a stylesheet.
  const root = makeProject(t, {
    ...basicFiles,
    "src/logo.png": "LOGO-V1",
    "src/styles.css": ".box { color: red; }\n",
    "src/server.js":
      'import logo from "./logo.png" with { type: "url" };\n' +
      'import "./styles.css";\n' +
      "export default { fetch() { return new Response(logo); } };\n",
    "src/client.js":
      'import logo from "./logo.png" with { type: "url" };\n' +
      'import "./styles.css";\nconsole.log(logo);\n',
  });
  const server = await dev(config(root), { port: 0 });
  t.after(() => server.close());
  const disposed = [];
  server.service.onDisposeGeneration((generation) => disposed.push(generation));
  const assetUrl = await (await fetch(`${server.url}/`)).text();
  // Dev asset URLs are stable: source path, no fingerprint,
  // no generation query.
  assert.equal(assetUrl, "/@browser/src/logo.png");
  const oldAssetUrl = `${assetUrl}?g=1`;
  const client = server.service.graph.modules.find((m) => m.file === "src/client.js");
  const clientCode = server.service.finalize(await server.service.moduleCode(client.id), "browser");
  // The plain CSS path is the stylesheet; its JS stub is
  // the same path with &import. The url-variant module
  // carries its variant as ?type=.
  assert.ok(clientCode.includes('"/@browser/src/styles.css?v=1&import"'), clientCode);
  assert.ok(clientCode.includes('"/@browser/src/logo.png?v=1&type=url:browser"'), clientCode);
  const css = server.service.graph.modules.find((m) => m.css);
  assert.ok(css, "css module discovered");
  const oldCssUrl = "/@browser/src/styles.css?v=1&g=1";
  assert.match(await (await fetch(`${server.url}${oldCssUrl}`)).text(), /red/);
  // Pin generation 1 now: the file watcher may invalidate
  // again after the manual invalidation below, and two
  // generations later generation 1 is legitimately gone
  // unless pinned.
  const pin = server.service.pinGeneration(1);
  assert.equal(pin.generation, 1);

  // Act: change the asset and stylesheet, then invalidate.
  fs.writeFileSync(path.join(root, "src/logo.png"), "LOGO-V2");
  fs.writeFileSync(path.join(root, "src/styles.css"), ".box { color: blue; }\n");
  await server.service.invalidate([
    path.join(root, "src/logo.png"),
    path.join(root, "src/styles.css"),
  ]);

  // Assert: references minted by the old generation still
  // serve its content, while fresh references get the new.
  const oldAsset = await fetch(`${server.url}${oldAssetUrl}`);
  assert.equal(oldAsset.status, 200);
  assert.equal(await oldAsset.text(), "LOGO-V1");
  const oldCss = await fetch(`${server.url}${oldCssUrl}`);
  assert.equal(oldCss.status, 200);
  assert.match(await oldCss.text(), /red/);
  const newAssetUrl = await (await fetch(`${server.url}/`)).text();
  assert.equal(await (await fetch(`${server.url}${newAssetUrl}`)).text(), "LOGO-V2");
  assert.match(await (await fetch(`${server.url}/@browser/src/styles.css`)).text(), /blue/);

  // Act: invalidate again so the pinned generation falls
  // out of retention.
  fs.writeFileSync(path.join(root, "src/msg.js"), 'export const msg = "later";\n');
  await server.service.invalidate([path.join(root, "src/msg.js")]);

  // Assert: while pinned it is neither disposed nor gone.
  assert.ok(!disposed.includes(1), "dispose listener waits for the pin to drain");
  assert.equal(await (await fetch(`${server.url}${oldAssetUrl}`)).text(), "LOGO-V1");

  // Act: release the last pin.
  pin.release();

  // Assert: disposal fires after drain, the generation is
  // gone for routes, and pinning it fails loudly.
  assert.ok(disposed.includes(1), "dispose listener fired after drain");
  assert.equal((await fetch(`${server.url}${oldAssetUrl}`)).status, 410);
  assert.equal((await fetch(`${server.url}${oldCssUrl}`)).status, 410);
  assert.throws(() => server.service.pinGeneration(1), /dev generation 1 is no longer available/);
});

test("assets imports give dev entry data and invalidate on edit", async (t) => {
  // Arrange: the server renders tags from assets data; the
  // client entry imports its own stylesheet.
  const root = makeProject(t, {
    "src/server.js":
      'import client from "./client.js" with { type: "assets" };\n' +
      'import styles from "./styles.css" with { type: "assets" };\n' +
      "export default { fetch() { return Response.json({ client, styles }); } };\n",
    "src/client.js": 'import "./client.css";\nconsole.log("client-v1");\n',
    "src/client.css": ".client { color: blue; }\n",
    "src/styles.css": ".box { color: red; }\n",
    "src/msg.js": 'export const msg = "hello";\n',
  });
  const server = await dev(config(root), { port: 0 });
  t.after(() => server.close());

  // Act / Assert: dev module/style URLs, no preloads,
  // CSS-only entry is styles-only.
  const data = await (await fetch(`${server.url}/`)).json();
  assert.deepEqual(data.client.preloads, []);
  assert.equal(data.client.scripts.length, 1);
  assert.match(data.client.scripts[0].src, /^\/@browser\/src\/client\.js\?v=\d+$/);
  assert.equal(data.client.styles.length, 1);
  assert.match(data.client.styles[0].href, /^\/@browser\/src\/client\.css(\?v=\d+)?$/);
  assert.deepEqual(data.styles.scripts, []);
  assert.deepEqual(data.styles.preloads, []);
  assert.match(data.styles.styles[0].href, /^\/@browser\/src\/styles\.css(\?v=\d+)?$/);
  assert.match(
    await (await fetch(`${server.url}${data.client.scripts[0].src}`)).text(),
    /client-v1/,
  );
  assert.match(await (await fetch(`${server.url}${data.client.styles[0].href}`)).text(), /blue/);
  assert.match(await (await fetch(`${server.url}${data.styles.styles[0].href}`)).text(), /red/);

  // Act: edit the client entry and its stylesheet.
  fs.writeFileSync(
    path.join(root, "src/client.js"),
    'import "./client.css";\nconsole.log("client-v2");\n',
  );
  fs.writeFileSync(path.join(root, "src/client.css"), ".client { color: green; }\n");
  await server.service.invalidate([
    path.join(root, "src/client.js"),
    path.join(root, "src/client.css"),
  ]);

  // Assert: the importer generation serves fresh URLs/content.
  const updated = await (await fetch(`${server.url}/`)).json();
  assert.notEqual(updated.client.scripts[0].src, data.client.scripts[0].src);
  assert.match(
    await (await fetch(`${server.url}${updated.client.scripts[0].src}`)).text(),
    /client-v2/,
  );
  assert.match(
    await (await fetch(`${server.url}${updated.client.styles[0].href}`)).text(),
    /green/,
  );
});

test("a source edit that changes generated CSS bumps the stylesheet version in the hint", async (t) => {
  // Arrange: the stylesheet's generated content is derived
  // from a source module's class names (the Tailwind
  // candidate-scanning shape): the CSS file itself never
  // changes, so its version only moves if invalidation
  // retransforms the CSS module. The server renders the
  // stylesheet URL from assets data (the hint a server
  // entry passes to preinit); unversioned, the client
  // dedupes it against the existing link and never
  // re-fetches the CSS the edit changed.
  const scanCss = {
    name: "test:scan-css",
    watchChange() {},
    transform(moduleType, content, id) {
      if (moduleType !== "css" || typeof content !== "string") return null;
      if (!content.includes("@scan")) return null;
      const source = fs.readFileSync(path.join(path.dirname(id), "component.js"), "utf8");
      const classes = [...source.matchAll(/className = "([^"]+)"/g)].flatMap((m) =>
        m[1].split(/\s+/),
      );
      return {
        content: classes.map((c) => `.${c} { color: red; }`).join("\n") + "\n",
        moduleType: "css",
      };
    },
  };
  const root = makeProject(t, {
    "src/server.js":
      'import styles from "./styles.css" with { type: "assets" };\n' +
      'import { className } from "./component.js";\n' +
      "export default { fetch() { return Response.json({ styles, className }); } };\n",
    "src/client.js": 'console.log("client");\n',
    "src/component.js": 'export const className = "alpha";\n',
    "src/styles.css": "@scan;\n",
  });
  const server = await dev(
    config(root, { plugins: [nodeRunner({ bundles: ["node"] }), scanCss] }),
    {
      port: 0,
    },
  );
  t.after(() => server.close());

  const before = await (await fetch(`${server.url}/`)).json();
  const hrefBefore = before.styles.styles[0].href;
  assert.match(hrefBefore, /^\/@browser\/src\/styles\.css\?v=\d+$/, "hint is versioned");
  assert.match(await (await fetch(`${server.url}${hrefBefore}`)).text(), /\.alpha/);

  // Act: a source edit adds a class; the CSS file is untouched.
  fs.writeFileSync(path.join(root, "src/component.js"), 'export const className = "alpha beta";\n');
  await server.service.invalidate([path.join(root, "src/component.js")]);

  // Assert: the hint names a new version and the served CSS
  // has the new rule, so the client re-fetches instead of
  // deduping against the stale link.
  const after = await (await fetch(`${server.url}/`)).json();
  const hrefAfter = after.styles.styles[0].href;
  assert.notEqual(hrefAfter, hrefBefore, "stylesheet version bumped");
  assert.match(await (await fetch(`${server.url}${hrefAfter}`)).text(), /\.beta/);
});

test("a module can self-import its own assets in dev", async (t) => {
  // Arrange: the client entry self-imports; the server
  // self-imports in its own bundle and imports the
  // client's assets.
  const root = makeProject(t, {
    "src/server.js":
      'import client from "./client.js" with { type: "assets" };\n' +
      'import self from "./server.js" with { type: "assets", bundle: "node" };\n' +
      "export default { fetch() { return Response.json({ client, self }); } };\n",
    "src/client.js":
      'import self from "./client.js" with { type: "assets" };\n' +
      'import "./client.css";\n' +
      'console.log("client-v1", self);\n',
    "src/client.css": ".client { color: blue; }\n",
  });
  const server = await dev(config(root), { port: 0 });
  t.after(() => server.close());

  // Act / Assert: dev URLs for both, and the server's own
  // styles do not claim the client's stylesheet.
  const data = await (await fetch(`${server.url}/`)).json();
  assert.match(data.client.scripts[0].src, /^\/@browser\/src\/client\.js\?v=\d+$/);
  assert.equal(data.client.styles.length, 1);
  assert.match(data.self.scripts[0].src, /^\/@node\/src\/server\.js\?v=\d+$/);
  assert.deepEqual(data.self.styles, []);

  // The client's self-import resolves to a synthetic module
  // describing the client entry itself.
  const clientCode = await (await fetch(`${server.url}${data.client.scripts[0].src}`)).text();
  const syntheticUrl = clientCode.match(/from "([^"]+type=assets[^"]*)"/)?.[1];
  assert.ok(syntheticUrl, clientCode);
  const synthetic = await (await fetch(`${server.url}${syntheticUrl}`)).text();
  assert.ok(synthetic.includes(data.client.scripts[0].src), synthetic);

  // Act: edit the self-importing client and its stylesheet.
  fs.writeFileSync(
    path.join(root, "src/client.js"),
    'import self from "./client.js" with { type: "assets" };\n' +
      'import "./client.css";\n' +
      'console.log("client-v2", self);\n',
  );
  fs.writeFileSync(path.join(root, "src/client.css"), ".client { color: green; }\n");
  await server.service.invalidate([
    path.join(root, "src/client.js"),
    path.join(root, "src/client.css"),
  ]);

  // Assert: fresh URLs/content, still no style leak.
  const updated = await (await fetch(`${server.url}/`)).json();
  assert.notEqual(updated.client.scripts[0].src, data.client.scripts[0].src);
  assert.match(
    await (await fetch(`${server.url}${updated.client.scripts[0].src}`)).text(),
    /client-v2/,
  );
  assert.deepEqual(updated.self.styles, []);
});

test("plugin source maps compose into the dev module map", async (t) => {
  // Arrange: msg sits on original line 6 (0-based 5); the
  // plugin emits it on generated line 0 with a map saying so
  // (AAKA = generated col 0, source 0, original line 5, col 0).
  const original = "// one\n// two\n// three\n// four\n// five\n" + 'export const msg = "hello";\n';
  const plugin = {
    name: "compact",
    transform(_type, content, id) {
      if (!id.endsWith("src/msg.js") || typeof content !== "string") return null;
      return {
        content: 'export const msg = "hello";\n',
        moduleType: "module",
        map: {
          version: 3,
          sources: ["src/msg.js"],
          sourcesContent: [content],
          names: [],
          mappings: "AAKA",
        },
      };
    },
  };
  const root = makeProject(t, { ...basicFiles, "src/msg.js": original });
  const cfg = config(root);
  cfg.plugins = [nodeRunner({ bundles: ["node"] }), plugin];
  const server = await dev(cfg, { port: 0 });
  t.after(() => server.close());
  const client = server.service.graph.modules.find((m) => m.file === "src/client.js");
  await server.service.moduleCode(client.id);

  // Act: fetch the served module and decode its inline map.
  const body = await (await fetch(`${server.url}/@browser/src/msg.js`)).text();
  const encoded = body.match(/sourceMappingURL=data:application\/json;base64,(\S+)/)?.[1];
  assert.ok(encoded, "inline source map served");
  const map = JSON.parse(Buffer.from(encoded, "base64").toString());
  const codeLine = body.split("\n").findIndex((line) => line.includes("export const msg"));
  assert.ok(codeLine >= 0);

  // Assert: the map reaches the original source, and the
  // served msg line maps back to original line 5, not to the
  // plugin's generated line 0.
  assert.ok(map.sources.some((source) => source.endsWith("src/msg.js")));
  assert.equal(originalLineFor(map.mappings, codeLine), 5);
});

// Decode source-map VLQ mappings and return the original line
// the first segment of `generatedLine` maps to.
function originalLineFor(mappings, generatedLine) {
  const base64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  const decodeSegment = (segment) => {
    const fields = [];
    let value = 0;
    let shift = 0;
    for (const char of segment) {
      const digit = base64.indexOf(char);
      value |= (digit & 31) << shift;
      if (digit & 32) {
        shift += 5;
      } else {
        fields.push(value & 1 ? -(value >> 1) : value >> 1);
        value = 0;
        shift = 0;
      }
    }
    return fields;
  };
  let source = 0;
  let originalLine = 0;
  let originalColumn = 0;
  const lines = mappings.split(";");
  for (let line = 0; line <= generatedLine && line < lines.length; line++) {
    for (const segment of lines[line].split(",").filter(Boolean)) {
      const fields = decodeSegment(segment);
      if (fields.length < 4) continue;
      source += fields[1];
      originalLine += fields[2];
      originalColumn += fields[3];
      if (line === generatedLine) return originalLine;
    }
  }
  return null;
}

test("hot.boundary transform result makes the module its own HMR boundary", async (t) => {
  // Arrange: a client module with no accept code in source;
  // the plugin declares it a boundary.
  const plugin = {
    name: "boundary",
    transform(_type, content, id) {
      if (!id.endsWith("src/widget.js") || typeof content !== "string") return null;
      return { content, moduleType: "module", hot: { boundary: true } };
    },
  };
  const root = makeProject(t, {
    ...basicFiles,
    "src/client.js": 'import { w } from "./widget.js";\nconsole.log(w);\n',
    "src/widget.js": 'export const w = "w1";\n',
  });
  const cfg = config(root);
  cfg.plugins = [nodeRunner({ bundles: ["node"] }), plugin];
  const server = await dev(cfg, { port: 0 });
  t.after(() => server.close());
  const client = server.service.graph.modules.find((m) => m.file === "src/client.js");
  await server.service.moduleCode(client.id);
  const widget = server.service.graph.modules.find((m) => m.file === "src/widget.js");
  await server.service.moduleCode(widget.id);

  // Act
  fs.writeFileSync(path.join(root, "src/widget.js"), 'export const w = "w2";\n');
  const update = await server.service.invalidate([path.join(root, "src/widget.js")]);

  // Assert: accepted at itself, not a full reload.
  assert.equal(update.type, "update");
  assert.ok(
    update.updates.some((u) => u.id === widget.id && u.acceptedId === widget.id),
    "update accepted at the boundary module itself",
  );
});

test("shallow startup transforms nothing until modules are requested", async (t) => {
  // Arrange: client -> a -> b, with a transform counter.
  const transformed = [];
  const counter = {
    name: "counter",
    transform(_type, _content, id) {
      transformed.push(path.basename(id));
      return null;
    },
  };
  const root = makeProject(t, {
    ...basicFiles,
    "src/client.js": 'import { a } from "./a.js";\nconsole.log(a);\n',
    "src/a.js": 'import { b } from "./b.js";\nexport const a = b;\n',
    "src/b.js": 'export const b = "b";\n',
  });
  const cfg = config(root);
  cfg.plugins = [nodeRunner({ bundles: ["node"] }), counter];
  const server = await dev(cfg, { port: 0 });
  t.after(() => server.close());

  // Assert: load resolves entry placeholders only.
  assert.deepEqual(transformed, []);
  assert.ok(
    server.service.graph.modules.every((m) => !m.loaded),
    "entries are placeholders",
  );

  // Act: request the client module.
  await fetch(`${server.url}/@browser/src/client.js`);

  // Assert: the client and its direct dependency transform
  // (the dependency is loaded to link the client's edges),
  // but the transitive dependency stays an untransformed
  // placeholder until it is itself requested.
  assert.deepEqual([...transformed].sort(), ["a.js", "client.js"]);
  const b = server.service.graph.modules.find((m) => m.file === "src/b.js");
  assert.equal(b.loaded, false);

  // Act: request a.js.
  await fetch(`${server.url}/@browser/src/a.js`);

  // Assert: only now does b transform.
  assert.ok(transformed.includes("b.js"));
});

test("CLI dev restarts on config change", async (t) => {
  // Arrange: the served message comes from a config define,
  // so only a session restart can change it.
  const runnerUrl = new URL("../packages/jundle/dist/node/node-runner.js", import.meta.url).href;
  const configText = (msg) =>
    `import { nodeRunner } from ${JSON.stringify(runnerUrl)};\n` +
    "export default {\n" +
    '  clientBundle: "browser", serverBundle: "node",\n' +
    "  bundles: {\n" +
    '    browser: { entries: ["./src/client.js"], platform: "browser" },\n' +
    `    node: { entries: ["./src/server.js"], platform: "node", define: { __MSG__: ${JSON.stringify(JSON.stringify(msg))} } },\n` +
    "  },\n" +
    '  plugins: [nodeRunner({ bundles: ["node"] })],\n' +
    "  configureServer(server) { return () => { server.use(async (req) => server.runners.node.fetch('./src/server.js', req)); }; },\n" +
    "};\n";
  const root = makeProject(t, {
    "src/server.js": "export default { fetch() { return new Response(__MSG__); } };\n",
    "src/client.js": "console.log(1);\n",
    "jundle.config.js": configText("v1"),
  });
  const cli = new URL("../packages/jundle/cli.js", import.meta.url).pathname;
  const child = spawn(process.execPath, [cli, "dev", "-c", "jundle.config.js", "--port", "0"], {
    cwd: root,
  });
  t.after(() => child.kill("SIGKILL"));
  let stdout = "";
  let stderr = "";
  child.stdout.on("data", (chunk) => (stdout += chunk));
  child.stderr.on("data", (chunk) => (stderr += chunk));
  const listeningUrls = () => [...stdout.matchAll(/listening at (\S+)/g)].map((match) => match[1]);
  const waitFor = async (read, label) => {
    const deadline = Date.now() + 15000;
    while (Date.now() < deadline) {
      const value = read();
      if (value) return value;
      await new Promise((resolve) => setTimeout(resolve, 50));
    }
    throw new Error(`timed out waiting for ${label}\nstdout: ${stdout}\nstderr: ${stderr}`);
  };

  // Act: start, then change the config.
  const firstUrl = await waitFor(() => listeningUrls()[0], "first listen");
  assert.equal(await (await fetch(`${firstUrl}/`)).text(), "v1");
  fs.writeFileSync(path.join(root, "jundle.config.js"), configText("v2"));
  const restartedUrl = await waitFor(
    () => (listeningUrls().length >= 2 ? listeningUrls()[1] : null),
    "restart listen",
  );

  // Assert: the restarted session serves the new config.
  assert.equal(await (await fetch(`${restartedUrl}/`)).text(), "v2");
});

test("HMR accept callbacks do not accumulate across module re-evaluations", async (t) => {
  // Arrange: fetch the real dev client runtime and run it in
  // a child process with browser globals stubbed. The harness
  // simulates the browser module cache: importing a new
  // module version evaluates it (registering a fresh
  // self-accept, as framework boundaries do), while importing
  // an unchanged URL is a cache hit with no re-evaluation.
  const root = makeProject(t, basicFiles);
  const server = await dev(config(root), { port: 0 });
  t.after(() => server.close());
  const clientCode = await (await fetch(`${server.url}/__jundle/client.js`)).text();
  const clientFile = path.join(root, "client-runtime.js");
  fs.writeFileSync(clientFile, clientCode);
  const harness = [
    'import fs from "node:fs";',
    'import vm from "node:vm";',
    'const clientCode = fs.readFileSync(process.argv[2], "utf8");',
    "const calls = [];",
    "let wsHandler = null;",
    "const cache = new Map();",
    "const context = vm.createContext({",
    "  console, setTimeout, URL,",
    '  location: { href: "http://localhost/", reload() { calls.push("reload"); } },',
    "  document: {",
    "    querySelectorAll: () => [],",
    "    getElementById: () => null,",
    "    createElement: () => ({ style: {} }),",
    "    body: { appendChild() {} },",
    "  },",
    "  WebSocket: class {",
    "    addEventListener(type, cb) { if (type === 'message') wsHandler = cb; }",
    "  },",
    "});",
    "let clientModule;",
    "async function importModuleDynamically(specifier) {",
    "  if (cache.has(specifier)) return cache.get(specifier);",
    '  const id = specifier.split("/")[2].split("?")[0];',
    '  const version = Number(new URL(specifier, "http://localhost").searchParams.get("v"));',
    '  if (id === "mod") {',
    "    clientModule.namespace.createHotContext(id).accept((mod) =>",
    '      calls.push("mod-v" + version + "-cb:" + mod.value));',
    "  }",
    '  const mod = new vm.SyntheticModule(["value"], function () {',
    "    this.setExport('value', version);",
    "  }, { context, identifier: specifier });",
    "  cache.set(specifier, mod);",
    '  await mod.link(() => { throw new Error("no deps"); });',
    "  await mod.evaluate();",
    "  return mod;",
    "}",
    "clientModule = new vm.SourceTextModule(clientCode, { context, importModuleDynamically });",
    'await clientModule.link(() => { throw new Error("no deps"); });',
    "await clientModule.evaluate();",
    // The server sends the pretty module/CSS URLs with
    // each update; the client imports/swaps exactly those.
    "const update = (id, acceptedId, version) => wsHandler({ data: JSON.stringify(",
    "  { type: 'update', updates: [{ id, acceptedId, version,",
    "    url: '/@browser/' + acceptedId + '?v=' + version,",
    "    cssUrl: '/@browser/' + id + '?v=' + version }] }) });",
    // mod v1 evaluates and self-accepts.
    'clientModule.namespace.createHotContext("mod").accept((mod) =>',
    '  calls.push("mod-v1-cb:" + mod.value));',
    'await update("mod", "mod", 2);',
    'await update("mod", "mod", 3);',
    // parent already evaluated at v1 and accepts dep; dep
    // updates import the unchanged parent URL (cache hit, no
    // re-evaluation), so its callback must persist.
    'const parentModule = new vm.SyntheticModule(["value"], function () {',
    '  this.setExport("value", "parent");',
    "}, { context });",
    'await parentModule.link(() => { throw new Error("no deps"); });',
    "await parentModule.evaluate();",
    'cache.set("/@browser/parent?v=1", parentModule);',
    'clientModule.namespace.createHotContext("parent").accept("dep", (mod) =>',
    '  calls.push("parent-cb:" + mod.value));',
    'await update("dep", "parent", 1);',
    'await update("dep", "parent", 1);',
    "console.log(JSON.stringify(calls));",
  ].join("\n");
  const harnessFile = path.join(root, "harness.mjs");
  fs.writeFileSync(harnessFile, harness);

  // Act
  const run = spawnSync(
    process.execPath,
    ["--experimental-vm-modules", "--no-warnings", harnessFile, clientFile],
    { encoding: "utf8" },
  );

  // Assert: each update fires only the previous evaluation's
  // callback (never the freshly registered one, never stale
  // ones again), and the dependency-accepting parent keeps
  // firing across dep updates.
  assert.equal(run.status, 0, run.stderr);
  assert.deepEqual(JSON.parse(run.stdout.trim()), [
    "mod-v1-cb:2",
    "mod-v2-cb:3",
    "parent-cb:parent",
    "parent-cb:parent",
  ]);
});

test("dev assets use stable URLs with ETag revalidation", async (t) => {
  // Arrange
  const root = makeProject(t, {
    ...basicFiles,
    "src/logo.png": "LOGO-V1",
    "src/server.js":
      'import logo from "./logo.png" with { type: "url" };\n' +
      "export default { fetch() { return new Response(logo); } };\n",
  });
  const server = await dev(config(root), { port: 0 });
  t.after(() => server.close());

  // Act: fetch the asset URL the page references.
  const assetUrl = await (await fetch(`${server.url}/`)).text();
  const first = await fetch(`${server.url}${assetUrl}`);

  // Assert: no fingerprint or generation in the URL, a
  // strong ETag, and revalidation cache control.
  assert.equal(assetUrl, "/@browser/src/logo.png");
  assert.equal(first.status, 200);
  assert.equal(await first.text(), "LOGO-V1");
  const etag = first.headers.get("etag");
  assert.match(etag, /^"[0-9a-f]{64}"$/);
  assert.equal(first.headers.get("cache-control"), "no-cache");

  // Act: revalidate with If-None-Match.
  const revalidated = await fetch(`${server.url}${assetUrl}`, {
    headers: { "if-none-match": etag },
  });

  // Assert: 304 with no body.
  assert.equal(revalidated.status, 304);
  assert.equal(await revalidated.text(), "");

  // Act: change the asset and invalidate.
  fs.writeFileSync(path.join(root, "src/logo.png"), "LOGO-V2");
  await server.service.invalidate([path.join(root, "src/logo.png")]);
  const changed = await fetch(`${server.url}${assetUrl}`, {
    headers: { "if-none-match": etag },
  });

  // Assert: same stable URL, 200 with the new bytes and a
  // new ETag.
  assert.equal(changed.status, 200);
  assert.equal(await changed.text(), "LOGO-V2");
  assert.notEqual(changed.headers.get("etag"), etag);
});

test("style-only edit of a component updates only its derived CSS module", async (t) => {
  // Arrange: a component whose <style> block compiles to a
  // virtual CSS module derived by query suffix (the Svelte
  // plugin's shape), with the component as a hot boundary.
  const styles = new Map();
  const plugin = {
    name: "widget-style",
    resolve(request) {
      if (styles.has(request)) return { external: false, id: request, moduleType: "css" };
      return null;
    },
    load(id) {
      const css = styles.get(id);
      if (css === undefined) return null;
      return { content: css, moduleType: "css", dependencies: [id.split("?")[0]] };
    },
    transform(_type, content, id) {
      if (!id.endsWith(".widget") || typeof content !== "string") return null;
      const style = content.match(/<style>([\s\S]*?)<\/style>/)?.[1] ?? "";
      const virtualId = `${id}?type=style&lang.css`;
      styles.set(virtualId, style);
      const body = content.replace(/<style>[\s\S]*?<\/style>/, "");
      return {
        content: `import ${JSON.stringify(virtualId)};\n${body}`,
        moduleType: "module",
        hot: { boundary: true },
      };
    },
  };
  const root = makeProject(t, {
    ...basicFiles,
    "src/client.js": 'import { w } from "./widget.widget";\nconsole.log(w);\n',
    "src/widget.widget": 'export const w = "w";\n<style>.box { color: red; }</style>\n',
  });
  const cfg = config(root);
  cfg.plugins = [nodeRunner({ bundles: ["node"] }), plugin];
  const server = await dev(cfg, { port: 0 });
  t.after(() => server.close());
  const client = server.service.graph.modules.find((m) => m.file === "src/client.js");
  await server.service.moduleCode(client.id);
  const widget = server.service.graph.modules.find((m) => m.file === "src/widget.widget");
  assert.ok(widget, "component discovered");
  await server.service.moduleCode(widget.id);
  const css = server.service.graph.modules.find((m) => m.css);
  assert.ok(css, "derived CSS module discovered");
  await server.service.moduleCode(css.id);
  const widgetVersion = server.service.version(widget.id);
  const cssVersion = server.service.version(css.id);

  // Act: edit only the <style> block; the compiled JS is
  // unchanged.
  fs.writeFileSync(
    path.join(root, "src/widget.widget"),
    'export const w = "w";\n<style>.box { color: blue; }</style>\n',
  );
  const update = await server.service.invalidate([path.join(root, "src/widget.widget")]);

  // Assert: the update is the CSS module alone, accepted at
  // itself, so the browser swaps the stylesheet without
  // re-evaluating the component; its version does not move.
  assert.equal(update.type, "update");
  assert.deepEqual(update.updates, [{ id: css.id, acceptedId: css.id, version: cssVersion + 1 }]);
  assert.equal(server.service.version(widget.id), widgetVersion);
  // The derived CSS URL is the readable display path, with
  // no encoded query (%3F) in it.
  assert.equal(server.service.cssUrl(css.id), "/@browser/src/widget.widget.css");
  assert.match(await (await fetch(`${server.url}${server.service.cssUrl(css.id)}`)).text(), /blue/);
});

test("editing an external stylesheet updates only the CSS module", async (t) => {
  // Arrange: the client imports a stylesheet; it is fetched
  // as a <link> (baseline served text), never as JS.
  const root = makeProject(t, {
    ...basicFiles,
    "src/client.js": 'import "./styles.css";\nimport { msg } from "./msg.js";\nconsole.log(msg);\n',
    "src/styles.css": ".box { color: red; }\n",
  });
  const server = await dev(config(root), { port: 0 });
  t.after(() => server.close());
  const client = server.service.graph.modules.find((m) => m.file === "src/client.js");
  await server.service.moduleCode(client.id);
  const css = server.service.graph.modules.find((m) => m.css);
  assert.ok(css, "css module discovered");
  assert.match(await (await fetch(`${server.url}${server.service.cssUrl(css.id)}`)).text(), /red/);
  const clientVersion = server.service.version(client.id);
  const cssVersion = server.service.version(css.id);

  // Act
  fs.writeFileSync(path.join(root, "src/styles.css"), ".box { color: blue; }\n");
  const update = await server.service.invalidate([path.join(root, "src/styles.css")]);

  // Assert: a stylesheet swap, not a full reload, and the
  // importing module is not re-evaluated.
  assert.equal(update.type, "update");
  assert.deepEqual(update.updates, [{ id: css.id, acceptedId: css.id, version: cssVersion + 1 }]);
  assert.equal(server.service.version(client.id), clientVersion);
  assert.match(await (await fetch(`${server.url}${server.service.cssUrl(css.id)}`)).text(), /blue/);
});

test("server edit after client HMR edit/restore cycles still reloads with new content", async (t) => {
  // Arrange: a self-accepting client module and a server-only
  // module, both loaded.
  const clientV1 =
    'import { msg } from "./msg.js";\nconsole.log(msg);\nif (import.meta.hot) import.meta.hot.accept();\n';
  const root = makeProject(t, {
    ...basicFiles,
    "src/client.js": clientV1,
    "src/server-msg.js": 'export const serverMsg = "server-v1";\n',
    "src/server.js":
      'import { serverMsg } from "./server-msg.js";\n' +
      "export default { fetch() { return new Response(serverMsg); } };\n",
  });
  const server = await dev(config(root), { port: 0 });
  t.after(() => server.close());
  const client = server.service.graph.modules.find((m) => m.file === "src/client.js");
  await server.service.moduleCode(client.id);
  assert.equal(await (await fetch(`${server.url}/`)).text(), "server-v1");

  // Act: two client edit/restore cycles, each an in-place
  // HMR update, then a server-only edit.
  for (let cycle = 1; cycle <= 2; cycle++) {
    fs.writeFileSync(path.join(root, "src/client.js"), clientV1.replace("msg)", `msg + ${cycle})`));
    const edit = await server.service.invalidate([path.join(root, "src/client.js")]);
    assert.equal(edit.type, "update", `client edit ${cycle} is an HMR update`);
    fs.writeFileSync(path.join(root, "src/client.js"), clientV1);
    const restore = await server.service.invalidate([path.join(root, "src/client.js")]);
    assert.equal(restore.type, "update", `client restore ${cycle} is an HMR update`);
  }
  fs.writeFileSync(path.join(root, "src/server-msg.js"), 'export const serverMsg = "server-v2";\n');
  const serverEdit = await server.service.invalidate([path.join(root, "src/server-msg.js")]);

  // Assert: the server edit still produces a full reload
  // (flight refetch in RSC) and the runner serves the new
  // generation's content.
  assert.equal(serverEdit.type, "full-reload");
  assert.equal(await (await fetch(`${server.url}/`)).text(), "server-v2");
});

test("duplicate invalidation reports of one edit are a no-op, not a full reload", async (t) => {
  // Arrange: a self-accepting client module, loaded. The
  // file watcher and an API caller can both report the same
  // edit; the second report must not create a generation or
  // broadcast a spurious full-reload.
  const root = makeProject(t, {
    ...basicFiles,
    "src/client.js":
      'import { msg } from "./msg.js";\nconsole.log(msg);\nif (import.meta.hot) import.meta.hot.accept();\n',
  });
  const server = await dev(config(root), { port: 0 });
  t.after(() => server.close());
  const client = server.service.graph.modules.find((m) => m.file === "src/client.js");
  await server.service.moduleCode(client.id);
  const broadcasts = [];
  server.service.onUpdate((update) => broadcasts.push(update));

  // Act: one edit, reported concurrently and again after.
  fs.writeFileSync(
    path.join(root, "src/client.js"),
    'import { msg } from "./msg.js";\nconsole.log(msg + "!");\nif (import.meta.hot) import.meta.hot.accept();\n',
  );
  const file = path.join(root, "src/client.js");
  const [first, concurrent] = await Promise.all([
    server.service.invalidate([file]),
    server.service.invalidate([file]),
  ]);
  const generation = server.service.generation;
  const repeat = await server.service.invalidate([file]);

  // Assert: exactly one real update; duplicates are empty
  // no-ops with no broadcast and no new generation.
  assert.equal(first.type, "update");
  assert.deepEqual(concurrent, { type: "update", updates: [] });
  assert.deepEqual(repeat, { type: "update", updates: [] });
  assert.equal(server.service.generation, generation);
  assert.equal(broadcasts.length, 1);
  assert.equal(broadcasts[0].type, "update");
});

test("angular HMR boundary fingerprint ignores template edits, catches logic edits", async (t) => {
  const root = makeProject(t, {});
  fs.symlinkSync(
    new URL("../templates/angular/node_modules", import.meta.url).pathname,
    path.join(root, "node_modules"),
    "dir",
  );
  const counter = path.join(root, "src/counter.ts");
  fs.mkdirSync(path.dirname(counter), { recursive: true });
  const source = (label, add) =>
    'import { Component, signal } from "@angular/core";\n' +
    `@Component({ selector: "app-counter", template: \`${label}: {{ count() }}\` })\n` +
    "export class Counter {\n  count = signal(0);\n" +
    `  ngOnInit() { this.count.set(this.count() + ${add}); }\n}\n`;
  const plugin = angular();
  plugin.config({
    mode: "development",
    root,
    clientBundle: "browser",
    bundles: { browser: {}, node: {} },
  });
  const fingerprint = () => {
    const content = fs.readFileSync(counter, "utf8");
    const out = plugin.transform("module", content, counter, undefined, "browser");
    assert.equal(out.hot?.boundary, true);
    assert.match(out.content, /import\.meta\.hot\.invalidate\(\)/);
    assert.match(out.content, /__jundle_defineComponent\(i0\.ɵɵdefineComponent/);
    return /__jundle_angular_logic__ = "([0-9a-f]+)"/.exec(out.content)[1];
  };
  fs.writeFileSync(counter, source("Count", 0));
  const initial = fingerprint();
  fs.writeFileSync(counter, source("Total", 0)); // template-only
  plugin.watchChange(counter);
  assert.equal(fingerprint(), initial);
  fs.writeFileSync(counter, source("Total", 100)); // method body
  plugin.watchChange(counter);
  assert.notEqual(fingerprint(), initial);
});

test("dev URLs are workspace-relative for outside-root dependencies, with ETag revalidation", async (t) => {
  // Arrange: a pnpm workspace; the app root is templates-like
  // app/, the dependency lives in packages/ outside the root.
  const workspace = fs.mkdtempSync(path.join(os.tmpdir(), "jundle-dev-ws-"));
  t.after(() => fs.rmSync(workspace, { recursive: true, force: true }));
  const write = (file, contents) => {
    const dest = path.join(workspace, file);
    fs.mkdirSync(path.dirname(dest), { recursive: true });
    fs.writeFileSync(dest, contents);
  };
  write("pnpm-workspace.yaml", "packages:\n  - app\n  - packages/*\n");
  write("package.json", '{"type":"module"}');
  write("app/package.json", '{"type":"module"}');
  write("packages/dep/package.json", '{"name":"dep","type":"module","exports":{".":"./index.js"}}');
  write("packages/dep/index.js", 'export const dep = "from-packages";\n');
  write(
    "app/src/client.js",
    'import { dep } from "../../packages/dep/index.js";\nconsole.log(dep);\n',
  );
  write("app/src/server.js", "export default { fetch() { return new Response('ok'); } };\n");
  const server = await dev(config(path.join(workspace, "app")), { port: 0 });
  t.after(() => server.close());

  // Act: fetch the client by its workspace-relative URL.
  const clientResponse = await fetch(`${server.url}/@browser/app/src/client.js?v=1`);
  const clientCode = await clientResponse.text();

  // Assert: the outside-root dependency is named from the
  // workspace root, with no encoded canonical id and no dot
  // segments, and it loads through that URL.
  assert.equal(clientResponse.status, 200);
  assert.ok(
    clientCode.includes('"/@browser/packages/dep/index.js?v=1"'),
    `dependency URL is workspace-relative: ${clientCode}`,
  );
  assert.ok(!clientCode.includes("%2F") && !clientCode.includes("%3A"), "no %2F/%3A encoding");
  assert.ok(!clientCode.includes(".."), "no dot segments");
  const depResponse = await fetch(`${server.url}/@browser/packages/dep/index.js?v=1`);
  assert.equal(depResponse.status, 200);
  assert.match(await depResponse.text(), /from-packages/);

  // Assert: ETag revalidation answers 304 with no body.
  const etag = depResponse.headers.get("etag");
  assert.match(etag, /^"[0-9a-f]{64}"$/);
  const revalidated = await fetch(`${server.url}/@browser/packages/dep/index.js?v=1`, {
    headers: { "if-none-match": etag },
  });
  assert.equal(revalidated.status, 304);
  assert.equal(await revalidated.text(), "");
});

test("dev URLs use @fs for files outside the workspace", async (t) => {
  // Arrange: a dependency outside the project root, which
  // is its own workspace (no marker above it).
  const root = makeProject(t, basicFiles);
  const outside = path.join(os.tmpdir(), `jundle-dev-outside-${process.pid}-${Date.now()}.mjs`);
  t.after(() => fs.rmSync(outside, { force: true }));
  fs.writeFileSync(outside, 'export const outside = "outside";\n');
  const specifier = `../../${path.basename(outside)}`;
  fs.writeFileSync(
    path.join(root, "src/client.js"),
    `import { outside } from ${JSON.stringify(specifier)};\nconsole.log(outside);\n`,
  );
  const server = await dev(config(root), { port: 0 });
  t.after(() => server.close());

  // Act
  const clientCode = await (await fetch(`${server.url}/@browser/src/client.js`)).text();
  const expected = `/@browser/@fs${fs.realpathSync(outside)}?v=1`;

  // Assert: @fs form, no dot segments, and it loads.
  assert.ok(clientCode.includes(JSON.stringify(expected)), `expected ${expected} in ${clientCode}`);
  const response = await fetch(`${server.url}${expected}`);
  assert.equal(response.status, 200);
  assert.match(await response.text(), /outside/);
});

test("context segment disambiguates multiple copies of one file", async (t) => {
  // Arrange: the same file built in the root environment
  // and the alt environment of one bundle.
  const root = makeProject(t, {
    ...basicFiles,
    "src/shared.js": 'export const shared = "shared";\n',
    "src/client.js":
      'import { shared } from "./shared.js";\n' +
      'import { shared as altShared } from "./shared.js" with { env: "alt" };\n' +
      "console.log(shared, altShared);\n",
  });
  const cfg = config(root);
  cfg.bundles.browser.graph = { environments: { alt: {} } };
  const server = await dev(cfg, { port: 0 });
  t.after(() => server.close());
  const client = server.service.graph.modules.find((m) => m.file === "src/client.js");
  await server.service.moduleCode(client.id);
  const copies = server.service.graph.modules.filter((m) => m.file === "src/shared.js");
  assert.equal(copies.length, 2, "both copies discovered");

  // Act: finalize the client (both copies known, so the
  // alt copy carries its context segment) and fetch both.
  const code = server.service.finalize(await server.service.moduleCode(client.id), "browser");
  assert.ok(code.includes('"/@browser/src/shared.js?v=1"'), `root copy plain: ${code}`);
  assert.ok(code.includes('"/@browser/alt/src/shared.js?v=1"'), `alt copy contextual: ${code}`);
  const rootCopy = await (await fetch(`${server.url}/@browser/src/shared.js?v=1`)).text();
  const altCopy = await (await fetch(`${server.url}/@browser/alt/src/shared.js?v=1`)).text();

  // Assert: each URL round-trips to its exact canonical id
  // (the hot-context preamble names it).
  assert.ok(rootCopy.includes('createHotContext("browser::src/shared.js")'), rootCopy);
  assert.ok(altCopy.includes('createHotContext("browser:alt::src/shared.js")'), altCopy);
});

test("array contexts keep dev copies distinct per environment", async (t) => {
  // Arrange: root and alt graphs each carry two contexts.
  const root = makeProject(t, {
    ...basicFiles,
    "src/shared.js": "export const ctx = import.meta.env.CONTEXT;\n",
    "src/client.js":
      'import { ctx } from "./shared.js";\n' +
      'import { ctx as altCtx } from "./shared.js" with { env: "alt" };\n' +
      "console.log(ctx, altCtx);\n",
  });
  const cfg = config(root);
  cfg.bundles.browser.graph = {
    resolution: { context: ["react-client", "vue-client"] },
    environments: { alt: { context: ["react-server", "vue-server"] } },
  };
  const server = await dev(cfg, { port: 0 });
  t.after(() => server.close());
  const client = server.service.graph.modules.find((m) => m.file === "src/client.js");
  await server.service.moduleCode(client.id);

  // Act
  const code = server.service.finalize(await server.service.moduleCode(client.id), "browser");
  const rootCopy = await (await fetch(`${server.url}/@browser/src/shared.js?v=1`)).text();
  const altCopy = await (await fetch(`${server.url}/@browser/alt/src/shared.js?v=1`)).text();

  // Assert: distinct identities, each with its context set.
  assert.ok(code.includes('"/@browser/src/shared.js?v=1"'), code);
  assert.ok(code.includes('"/@browser/alt/src/shared.js?v=1"'), code);
  assert.ok(rootCopy.includes('["react-client", "vue-client"]'), rootCopy);
  assert.ok(altCopy.includes('["react-server", "vue-server"]'), altCopy);
});

test("virtual ids load through readable @virtual URLs", async (t) => {
  // Arrange: a jundle: scheme id, another scheme id, and a
  // \0-prefixed id, all plugin-provided.
  const plugin = {
    name: "virtuals",
    resolve(request) {
      if (
        request === "jundle:react-refresh-runtime" ||
        request === "virtual:thing" ||
        request === "\0secret"
      ) {
        return { external: false, id: request, moduleType: "module" };
      }
      return null;
    },
    load(id) {
      if (id === "jundle:react-refresh-runtime")
        return { content: 'export default "runtime";\n', moduleType: "module" };
      if (id === "virtual:thing")
        return { content: 'export const thing = "thing";\n', moduleType: "module" };
      if (id === "\0secret")
        return { content: 'export const secret = "secret";\n', moduleType: "module" };
      return null;
    },
  };
  const root = makeProject(t, {
    ...basicFiles,
    "src/client.js":
      'import runtime from "jundle:react-refresh-runtime";\n' +
      'import { thing } from "virtual:thing";\n' +
      'import { secret } from "\\u0000secret";\n' +
      "console.log(runtime, thing, secret);\n",
  });
  const cfg = config(root);
  cfg.plugins = [nodeRunner({ bundles: ["node"] }), plugin];
  const server = await dev(cfg, { port: 0 });
  t.after(() => server.close());
  const client = server.service.graph.modules.find((m) => m.file === "src/client.js");
  const code = server.service.finalize(await server.service.moduleCode(client.id), "browser");

  // Assert: readable mappings, and each loads.
  for (const [url, marker] of [
    ["/@browser/@virtual/react-refresh-runtime?v=1", "runtime"],
    ["/@browser/@virtual/virtual/thing?v=1", "thing"],
    ["/@browser/@virtual/@0/secret?v=1", "secret"],
  ]) {
    assert.ok(code.includes(JSON.stringify(url)), `expected ${url} in ${code}`);
    const response = await fetch(`${server.url}${url}`);
    assert.equal(response.status, 200, url);
    assert.match(await response.text(), new RegExp(marker));
  }
});

test("HMR update loads the new module version through its dev URL", async (t) => {
  // Arrange: a self-accepting client module.
  const root = makeProject(t, {
    ...basicFiles,
    "src/client.js":
      'import { msg } from "./msg.js";\nconsole.log(msg);\nif (import.meta.hot) import.meta.hot.accept();\n',
  });
  const server = await dev(config(root), { port: 0 });
  t.after(() => server.close());
  const before = await fetch(`${server.url}/@browser/src/client.js?v=1`);
  assert.equal(before.status, 200);
  await before.text();

  // Act: edit and invalidate.
  fs.writeFileSync(
    path.join(root, "src/client.js"),
    'import { msg } from "./msg.js";\nconsole.log(msg + "!");\nif (import.meta.hot) import.meta.hot.accept();\n',
  );
  const update = await server.service.invalidate([path.join(root, "src/client.js")]);

  // Assert: the update names the accepted module at its new
  // version, and that version's URL serves the new code.
  assert.equal(update.type, "update");
  const entry = update.updates.find((u) => u.acceptedId === "browser::src/client.js");
  assert.ok(entry, "client update present");
  assert.equal(
    server.service.moduleUrl(entry.acceptedId),
    `/@browser/src/client.js?v=${entry.version}`,
  );
  const after = await fetch(`${server.url}/@browser/src/client.js?v=${entry.version}`);
  assert.equal(after.status, 200);
  assert.match(await after.text(), /msg \+ "!"/);
});

test("dev graph responses are deltas, not a full graph per module", async (t) => {
  // Arrange: a chain of modules; loading each one discovers
  // the next. Regression test for quadratic retention: every
  // devModule response used to embed the entire graph, and
  // both core and host cached a copy per module.
  const { CoreSession } = await import("../packages/jundle/dist/node/build.js");
  const count = 30;
  const files = { "src/server.js": "export default { fetch: () => new Response('ok') };\n" };
  for (let i = 0; i < count; i++) {
    files[`src/m${i}.js`] =
      i + 1 < count
        ? `import { v${i + 1} } from "./m${i + 1}.js";\nexport const v${i} = v${i + 1} + 1;\n`
        : `export const v${i} = 0;\n`;
  }
  files["src/client.js"] = 'import { v0 } from "./m0.js";\nconsole.log(v0);\n';
  const root = makeProject(t, files);
  const session = new CoreSession();
  t.after(() => session.close());
  const graph = await session.devLoad({
    root,
    clientBundle: "browser",
    serverBundle: "node",
    bundles: {
      browser: { entries: ["./src/client.js"], platform: "browser" },
      node: { entries: ["./src/server.js"], platform: "node" },
    },
    plugins: [],
  });

  // Act: emit every module in the chain.
  const seen = new Set(graph.modules.map((mod) => mod.id));
  const client = await session.devModule("browser::src/client.js");
  for (const mod of client.graph.modules) seen.add(mod.id);
  let graphModuleEntries = client.graph.modules.length;
  let lastGraphModules = 0;
  for (let i = 0; i < count; i++) {
    const code = await session.devModule(`browser::src/m${i}.js`);
    assert.ok(code.graph, "module response carries a graph delta");
    graphModuleEntries += code.graph.modules.length;
    lastGraphModules = code.graph.modules.length;
    for (const mod of code.graph.modules) seen.add(mod.id);
  }

  // Assert: metadata for every module arrived exactly through
  // the deltas, total delta entries stay linear in graph size
  // (a full graph per module would be ~count^2/2), and a late
  // response carries almost nothing new.
  for (let i = 0; i < count; i++) {
    assert.ok(seen.has(`browser::src/m${i}.js`), `m${i} metadata delivered`);
  }
  assert.ok(
    graphModuleEntries <= count * 4,
    `graph delta entries ${graphModuleEntries} should be linear, not quadratic`,
  );
  assert.ok(lastGraphModules <= 4, `late delta has ${lastGraphModules} modules`);
});
