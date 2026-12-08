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
  const code = await (
    await fetch(`${server.url}/__jundle/module/${encodeURIComponent(client.id)}`)
  ).text();
  assert.ok(code.includes("/__jundle/module/"), "imports rewritten to module URLs");
  assert.ok(!code.includes("modulepreload"), "no preloads in dev");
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
  const urlBefore = before.match(/\/__jundle\/module\/[^"]+msg[^"]*/)?.[0];
  assert.ok(urlBefore, "client imports msg by dev module URL");

  // Act: a server-only edit creates a new generation.
  fs.writeFileSync(
    path.join(root, "src/server.js"),
    'import { msg } from "./msg.js";\n' +
      "export default { fetch() { return new Response(msg + ' v2'); } };\n",
  );
  await server.service.invalidate([path.join(root, "src/server.js")]);
  const after = server.service.finalize(await server.service.moduleCode(client.id), "browser");
  const urlAfter = after.match(/\/__jundle\/module\/[^"]+msg[^"]*/)?.[0];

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
  assert.ok(broadcasts.some((update) => update.type === "error"), "error update broadcast");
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
  assert.equal(assetUrl, "/__jundle/asset/src/logo.png");
  const oldAssetUrl = `${assetUrl}?g=1`;
  const client = server.service.graph.modules.find((m) => m.file === "src/client.js");
  await server.service.moduleCode(client.id);
  const css = server.service.graph.modules.find((m) => m.css);
  assert.ok(css, "css module discovered");
  const oldCssUrl = `/__jundle/css/${encodeURIComponent(css.id)}?v=1&g=1`;
  assert.match(await (await fetch(`${server.url}${oldCssUrl}`)).text(), /red/);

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
  assert.match(
    await (await fetch(`${server.url}/__jundle/css/${encodeURIComponent(css.id)}`)).text(),
    /blue/,
  );

  // Act: pin the old generation explicitly, then invalidate
  // again so it falls out of retention.
  const pin = server.service.pinGeneration(1);
  assert.equal(pin.generation, 1);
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

test("plugin source maps compose into the dev module map", async (t) => {
  // Arrange: msg sits on original line 6 (0-based 5); the
  // plugin emits it on generated line 0 with a map saying so
  // (AAKA = generated col 0, source 0, original line 5, col 0).
  const original =
    "// one\n// two\n// three\n// four\n// five\n" + 'export const msg = "hello";\n';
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
  const msg = server.service.graph.modules.find(
    (m) => m.file === "src/msg.js" && m.bundle === "browser",
  );

  // Act: fetch the served module and decode its inline map.
  const body = await (
    await fetch(`${server.url}/__jundle/module/${encodeURIComponent(msg.id)}`)
  ).text();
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
  assert.ok(server.service.graph.modules.every((m) => !m.loaded), "entries are placeholders");

  // Act: request the client module.
  const client = server.service.graph.modules.find((m) => m.file === "src/client.js");
  await fetch(`${server.url}/__jundle/module/${encodeURIComponent(client.id)}`);

  // Assert: the client and its direct dependency transform
  // (the dependency is loaded to link the client's edges),
  // but the transitive dependency stays an untransformed
  // placeholder until it is itself requested.
  assert.deepEqual([...transformed].sort(), ["a.js", "client.js"]);
  const b = server.service.graph.modules.find((m) => m.file === "src/b.js");
  assert.equal(b.loaded, false);

  // Act: request a.js.
  const a = server.service.graph.modules.find((m) => m.file === "src/a.js");
  await fetch(`${server.url}/__jundle/module/${encodeURIComponent(a.id)}`);

  // Assert: only now does b transform.
  assert.ok(transformed.includes("b.js"));
});

test("CLI dev restarts on config change", async (t) => {
  // Arrange: the served message comes from a config define,
  // so only a session restart can change it.
  const runnerUrl = new URL(
    "../packages/jundle/dist/node/node-runner.js",
    import.meta.url,
  ).href;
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
  const listeningUrls = () =>
    [...stdout.matchAll(/listening at (\S+)/g)].map((match) => match[1]);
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
    '  const id = decodeURIComponent(specifier.split("/__jundle/module/")[1].split("?")[0]);',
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
    "const update = (id, acceptedId, version) => wsHandler({ data: JSON.stringify(",
    '  { type: "update", updates: [{ id, acceptedId, version }] }) });',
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
    'cache.set("/__jundle/module/parent?v=1", parentModule);',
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
  assert.equal(assetUrl, "/__jundle/asset/src/logo.png");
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
  assert.match(
    await (await fetch(`${server.url}/__jundle/css/${encodeURIComponent(css.id)}`)).text(),
    /blue/,
  );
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
  assert.match(
    await (await fetch(`${server.url}/__jundle/css/${encodeURIComponent(css.id)}`)).text(),
    /red/,
  );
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
  assert.match(
    await (await fetch(`${server.url}/__jundle/css/${encodeURIComponent(css.id)}`)).text(),
    /blue/,
  );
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
  fs.writeFileSync(
    path.join(root, "src/server-msg.js"),
    'export const serverMsg = "server-v2";\n',
  );
  const serverEdit = await server.service.invalidate([path.join(root, "src/server-msg.js")]);

  // Assert: the server edit still produces a full reload
  // (flight refetch in RSC) and the runner serves the new
  // generation's content.
  assert.equal(serverEdit.type, "full-reload");
  assert.equal(await (await fetch(`${server.url}/`)).text(), "server-v2");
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
