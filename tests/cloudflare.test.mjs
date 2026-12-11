// Behavior tests for @jundle/cloudflare: cloudflare
// dev dispatch through Miniflare/workerd with shallow
// transform-on-request module fallback, bindings from the
// Wrangler config, service bindings between bundles, and
// generation coexistence on edit.
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

import { cloudflare } from "../packages/jundle-cloudflare/dist/node/mod.js";
import { build, dev, watch } from "../packages/jundle/dist/node/mod.js";

function makeProject(t, files) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "jundle-cloudflare-"));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  fs.writeFileSync(path.join(root, "package.json"), '{"type":"module"}');
  for (const [file, contents] of Object.entries(files)) {
    const dest = path.join(root, file);
    fs.mkdirSync(path.dirname(dest), { recursive: true });
    fs.writeFileSync(dest, contents);
  }
  return root;
}

function wranglerConfig(extra = {}) {
  return JSON.stringify({
    name: "demo-worker",
    main: "src/index.js",
    compatibility_date: "2026-01-01",
    compatibility_flags: ["nodejs_compat"],
    ...extra,
  });
}

async function startDev(t, root, config) {
  const server = await dev(config, { port: 0 });
  t.after(() => server.close());
  return server;
}

async function poll(fn, timeoutMs = 5000) {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    const value = await fn();
    if (value) return value;
    if (Date.now() > deadline) return value;
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
}

const basicFiles = {
  "wrangler.jsonc": wranglerConfig({
    vars: { FOO: "bar", NUM: 42 },
    kv_namespaces: [{ binding: "KV", id: "kv-test" }],
    durable_objects: { bindings: [{ name: "DO", class_name: "MyDO" }] },
    migrations: [{ tag: "v1", new_sqlite_classes: ["MyDO"] }],
    queues: {
      producers: [{ binding: "Q", queue: "q1" }],
      consumers: [{ queue: "q1" }],
    },
    assets: { directory: "./public", binding: "ASSETS" },
    triggers: { crons: ["0 * * * *"] },
  }),
  ".dev.vars": "SECRET=s3cr3t\n",
  "public/hello.txt": "asset-hello",
  "static/robots.txt": "from-public-dir",
  "src/msg.js": 'export const msg = "hello";\n',
  "src/alt.js": 'export default { fetch() { return new Response("alt-entry"); } };\n',
  "src/index.js": `
import { msg } from "./msg.js";
import { DurableObject, env } from "cloudflare:workers";
import { readFileSync } from "node:fs";

export class MyDO extends DurableObject {
  async fetch() {
    const n = ((await this.ctx.storage.get("n")) ?? 0) + 1;
    await this.ctx.storage.put("n", n);
    return Response.json({ n });
  }
}

export default {
  async fetch(req, env2, ctx) {
    const url = new URL(req.url);
    if (url.pathname === "/") {
      return Response.json({
        msg,
        foo: env.FOO,
        foo2: env2.FOO,
        secret: env.SECRET,
        num: env.NUM,
        fs: typeof readFileSync,
        waitUntil: typeof ctx.waitUntil,
      });
    }
    if (url.pathname === "/kv") {
      const value = ((await env.KV.get("k")) ?? "") + "x";
      await env.KV.put("k", value);
      return new Response("kv=" + value);
    }
    if (url.pathname === "/do") {
      return env.DO.get(env.DO.idFromName("x")).fetch(req);
    }
    if (url.pathname === "/queue") {
      await env.Q.send({ hello: "world" });
      return new Response("queued");
    }
    if (url.pathname === "/queue-msg") {
      return new Response((await env.KV.get("queue-msg")) ?? "");
    }
    if (url.pathname === "/asset-binding") {
      return env.ASSETS.fetch(new Request(new URL("/hello.txt", req.url)));
    }
    if (url.pathname === "/echo") {
      return new Response("echo:" + (await req.text()));
    }
    if (url.pathname === "/stream") {
      const stream = new ReadableStream({
        start(controller) {
          controller.enqueue(new TextEncoder().encode("one"));
          setTimeout(() => {
            controller.enqueue(new TextEncoder().encode("two"));
            controller.close();
          }, 30);
        },
      });
      return new Response(stream);
    }
    if (url.pathname === "/slow") {
      await new Promise((resolve) => setTimeout(resolve, 800));
      return new Response(msg);
    }
    return new Response("worker:" + url.pathname, { status: 404 });
  },
  async scheduled() {},
  async queue(batch, env) {
    for (const message of batch.messages) {
      await env.KV.put("queue-msg", JSON.stringify(message.body));
      message.ack();
    }
  },
};
`,
};

function basicConfig(root, extra = {}) {
  return {
    root,
    bundles: { worker: {} },
    plugins: [cloudflare({ bundles: { worker: true } })],
    publicDir: "static",
    configureServer(server) {
      return () => {
        server.use(async (request) => {
          return server.runners.worker.fetch("./src/index.js", request);
        });
      };
    },
    ...extra,
  };
}

test("cloudflare runner dispatches fetch with bindings, DO, queue, and assets binding", async (t) => {
  const root = makeProject(t, basicFiles);
  const server = await startDev(t, root, basicConfig(root));

  // The config hook injected the Wrangler main as the bundle
  // entry and defaulted the platform from nodejs_compat.
  assert.deepEqual(server.service.graph.bundles.worker.entries, ["worker::src/index.js"]);
  assert.equal(server.service.graph.bundles.worker.platform, "node");
  assert.equal(server.runners.worker.import, undefined);

  // publicDir is served by the dev server before the runner.
  assert.equal(await (await fetch(`${server.url}/robots.txt`)).text(), "from-public-dir");

  const body = await (await fetch(`${server.url}/`)).json();
  assert.deepEqual(body, {
    msg: "hello",
    foo: "bar",
    foo2: "bar",
    secret: "s3cr3t",
    num: 42,
    fs: "function",
    waitUntil: "function",
  });

  // KV persists across requests (and to .wrangler/state).
  assert.equal(await (await fetch(`${server.url}/kv`)).text(), "kv=x");
  assert.equal(await (await fetch(`${server.url}/kv`)).text(), "kv=xx");
  assert.ok(fs.existsSync(path.join(root, ".wrangler", "state", "v3")));

  // Durable Object class re-exported through the synthetic main.
  assert.deepEqual(await (await fetch(`${server.url}/do`)).json(), { n: 1 });
  assert.deepEqual(await (await fetch(`${server.url}/do`)).json(), { n: 2 });

  // Queue producer -> consumer in the same Worker.
  assert.equal(await (await fetch(`${server.url}/queue`)).text(), "queued");
  const queueMsg = await poll(async () => {
    const text = await (await fetch(`${server.url}/queue-msg`)).text();
    return text || null;
  });
  assert.equal(queueMsg, '{"hello":"world"}');

  // Assets directory passed through: the ASSETS binding serves it,
  // and assets routing serves it before the Worker on dispatch.
  assert.equal(await (await fetch(`${server.url}/asset-binding`)).text(), "asset-hello");
  assert.equal(await (await fetch(`${server.url}/hello.txt`)).text(), "asset-hello");

  // Streaming request and response bodies.
  const echo = await fetch(`${server.url}/echo`, { method: "POST", body: "ping" });
  assert.equal(await echo.text(), "echo:ping");
  assert.equal(await (await fetch(`${server.url}/stream`)).text(), "onetwo");

  // An entry other than the Wrangler main, then back to main.
  const alt = await server.runners.worker.fetch("./src/alt.js", new Request("http://localhost/"));
  assert.equal(await alt.text(), "alt-entry");
  assert.equal((await (await fetch(`${server.url}/`)).json()).msg, "hello");

  // Abort propagates to the Worker dispatch.
  const abort = new AbortController();
  const slow = server.runners.worker.fetch(
    "./src/index.js",
    new Request("http://localhost/slow", { signal: abort.signal }),
  );
  setTimeout(() => abort.abort(), 100);
  await assert.rejects(slow, /abort/i);
});

test("cloudflare runner returns a Remix action redirect instead of following it", async (t) => {
  // The Remix v3 router lives in the remix template's
  // node_modules; link it into the scratch project so the worker
  // entry can import `remix/router` like a real app does.
  const remixPath = fileURLToPath(
    new URL("../templates/remix/node_modules/remix", import.meta.url),
  );
  assert.ok(fs.existsSync(remixPath), "remix template dependency is installed");
  const root = makeProject(t, {
    "wrangler.jsonc": wranglerConfig({ main: "src/router.js" }),
    "src/router.js": `
import { createController, createRouter } from "remix/router";
import { form, route } from "remix/routes";

const routes = {
  ...form("/submit"),
  ...route({ redir: "/redir", redirAbs: "/redir-abs", redirDead: "/redir-dead" }),
};

const controller = createController(routes, {
  actions: {
    index() {
      return new Response("submit form");
    },
    async action(context) {
      const formData = await context.request.formData();
      return Response.json({ name: formData.get("name") });
    },
    async redir() {
      return new Response(null, { status: 303, headers: { Location: "/submit" } });
    },
    async redirAbs(context) {
      const url = new URL(context.request.url);
      return new Response(null, {
        status: 303,
        headers: { Location: url.origin + "/submit" },
      });
    },
    async redirDead() {
      return new Response(null, {
        status: 303,
        headers: { Location: "http://localhost:9/nowhere" },
      });
    },
  },
});

const router = createRouter();
router.map(routes, controller);
export default router;
`,
  });
  fs.mkdirSync(path.join(root, "node_modules"), { recursive: true });
  fs.symlinkSync(remixPath, path.join(root, "node_modules", "remix"), "dir");
  const server = await startDev(t, root, {
    root,
    bundles: { worker: {} },
    plugins: [cloudflare({ bundles: { worker: true } })],
    configureServer(server) {
      return () => {
        server.use(async (request) => server.runners.worker.fetch("./src/router.js", request));
      };
    },
  });

  const post = (pathname, body) =>
    fetch(`${server.url}${pathname}`, {
      method: "POST",
      headers: { "content-type": "application/x-www-form-urlencoded" },
      body,
      redirect: "manual",
    });

  // Control: the form action itself works through the router.
  const submit = await post("/submit", "name=jacob&note=hello");
  assert.equal(submit.status, 200);
  assert.deepEqual(await submit.json(), { name: "jacob" });

  // A relative redirect flows back untouched instead of being
  // followed against workerd's internal origin (which used to
  // return the redirected-to page with a 200).
  const rel = await post("/redir", "name=jacob");
  assert.equal(rel.status, 303);
  assert.equal(rel.headers.get("location"), "/submit");
  assert.equal(await rel.text(), "");

  // An absolute redirect to a live URL flows back too.
  const abs = await post("/redir-abs", "name=jacob");
  assert.equal(abs.status, 303);
  assert.equal(abs.headers.get("location"), `${server.url}/submit`);

  // An absolute redirect to a dead URL must not fail with
  // `fetch failed`: the redirect is the response, and following
  // it is the caller's job.
  const dead = await post("/redir-dead", "name=jacob");
  assert.equal(dead.status, 303);
  assert.equal(dead.headers.get("location"), "http://localhost:9/nowhere");
});

test("service bindings between two bundles stay local in one Miniflare instance", async (t) => {
  const root = makeProject(t, {
    "wrangler.jsonc": wranglerConfig({
      name: "main-worker",
      services: [{ binding: "API", service: "api-worker" }],
    }),
    "workers/api/wrangler.jsonc": JSON.stringify({
      name: "api-worker",
      main: "src/index.js",
      compatibility_date: "2026-01-01",
      vars: { FOO: "api-foo" },
    }),
    "src/index.js": `
export default {
  async fetch(req, env) {
    const url = new URL(req.url);
    if (url.pathname === "/svc") {
      const response = await env.API.fetch("http://api/hello");
      return new Response("svc:" + (await response.text()));
    }
    return new Response("main:" + url.pathname);
  },
};
`,
    "workers/api/src/index.js": `
export default {
  fetch(req, env) {
    return new Response("api:" + new URL(req.url).pathname + ":" + env.FOO);
  },
};
`,
  });
  const server = await startDev(t, root, {
    root,
    bundles: { worker: {}, api: {} },
    plugins: [
      cloudflare({
        bundles: {
          worker: true,
          api: { configPath: "./workers/api/wrangler.jsonc" },
        },
      }),
    ],
    configureServer(server) {
      return () => {
        server.use(async (request) => server.runners.worker.fetch("./src/index.js", request));
      };
    },
  });

  assert.equal(await (await fetch(`${server.url}/svc`)).text(), "svc:api:/hello:api-foo");
  const direct = await server.runners.api.fetch(
    { request: "./workers/api/src/index.js" },
    new Request("http://localhost/direct"),
  );
  assert.equal(await direct.text(), "api:/direct:api-foo");
});

test("editing a module serves new code to new requests while in-flight finishes on the old generation", async (t) => {
  const root = makeProject(t, {
    "wrangler.jsonc": wranglerConfig({
      kv_namespaces: [{ binding: "KV", id: "kv-hmr" }],
    }),
    "src/msg.js": 'export const msg = "old";\n',
    "src/index.js": `
import { msg } from "./msg.js";
export default {
  async fetch(req, env) {
    const url = new URL(req.url);
    if (url.pathname === "/slow") {
      await env.KV.put("slow-started", "1");
      await new Promise((resolve) => setTimeout(resolve, 800));
      return new Response(msg);
    }
    if (url.pathname === "/kv") {
      const value = ((await env.KV.get("k")) ?? "") + "x";
      await env.KV.put("k", value);
      return new Response("kv=" + value);
    }
    if (url.pathname === "/kv-get") {
      return new Response((await env.KV.get(url.searchParams.get("key"))) ?? "");
    }
    return new Response(msg);
  },
};
`,
  });
  const server = await startDev(t, root, {
    root,
    bundles: { worker: {} },
    plugins: [cloudflare({ bundles: { worker: true } })],
  });
  const runner = server.runners.worker;
  const get = async (pathname) =>
    (await runner.fetch("./src/index.js", new Request(`http://localhost${pathname}`))).text();

  assert.equal(await get("/"), "old");
  assert.equal(await get("/kv"), "kv=x");

  const slow = get("/slow");
  const started = await poll(async () => (await get("/kv-get?key=slow-started")) || null);
  assert.equal(started, "1");

  fs.writeFileSync(path.join(root, "src/msg.js"), 'export const msg = "new";\n');
  await server.service.invalidate([path.join(root, "src/msg.js")]);

  assert.equal(await get("/"), "new");
  assert.equal(await slow, "old");
  // Binding state survives the generation change.
  assert.equal(await get("/kv"), "kv=xx");
});

test("named environment, config customizer, and define merging", async (t) => {
  const root = makeProject(t, {
    "wrangler.jsonc": wranglerConfig({
      vars: { FOO: "bar" },
      env: {
        staging: {
          vars: { FOO: "staging-foo" },
          define: { __DEFINED__: '"from-wrangler"', __OVERRIDE__: '"wrangler"' },
        },
      },
    }),
    ".dev.vars.staging": "SECRET=staging-secret\n",
    "src/index.js": `
export default {
  fetch(req, env) {
    return Response.json({
      foo: env.FOO,
      secret: env.SECRET,
      custom: env.CUSTOM,
      defined: __DEFINED__,
      override: __OVERRIDE__,
    });
  },
};
`,
  });
  const server = await startDev(t, root, {
    root,
    bundles: { worker: { define: { __OVERRIDE__: '"user"' } } },
    plugins: [
      cloudflare({
        bundles: {
          worker: {
            environment: "staging",
            persistState: false,
            config(config) {
              config.vars = { ...config.vars, CUSTOM: "yes" };
            },
          },
        },
      }),
    ],
  });
  const response = await server.runners.worker.fetch(
    "./src/index.js",
    new Request("http://localhost/"),
  );
  assert.deepEqual(await response.json(), {
    foo: "staging-foo",
    secret: "staging-secret",
    custom: "yes",
    defined: "from-wrangler",
    override: "user",
  });
});

test("unsafeEvalBinding defines eval in dev and leaves production output alone", async (t) => {
  const files = {
    "wrangler.jsonc": wranglerConfig(),
    "src/index.js": `
export default {
  fetch() {
    try {
      return Response.json({ sum: eval("1 + 2"), binding: typeof __JUNDLE_UNSAFE_EVAL_BINDING__ });
    } catch (error) {
      return Response.json({ error: String(error) });
    }
  },
};
`,
  };
  const root = makeProject(t, files);
  const config = {
    root,
    bundles: { worker: {} },
    plugins: [
      cloudflare({
        bundles: { worker: { persistState: false } },
        unsafeEvalBinding: "__JUNDLE_UNSAFE_EVAL_BINDING__",
      }),
    ],
  };
  const server = await startDev(t, root, config);
  const response = await server.runners.worker.fetch(
    "./src/index.js",
    new Request("http://localhost/"),
  );
  assert.deepEqual(await response.json(), { sum: 3, binding: "function" });
  await server.close();

  // A bundle can opt out of the runner-level binding; native
  // workerd eval then fails as usual.
  const optedOut = await startDev(t, root, {
    root,
    bundles: { worker: {} },
    plugins: [
      cloudflare({
        bundles: { worker: { persistState: false, unsafeEvalBinding: false } },
        unsafeEvalBinding: "__JUNDLE_UNSAFE_EVAL_BINDING__",
      }),
    ],
  });
  const optedOutResponse = await optedOut.runners.worker.fetch(
    "./src/index.js",
    new Request("http://localhost/"),
  );
  assert.match((await optedOutResponse.json()).error, /eval|Code generation/i);
  await optedOut.close();

  // Production build: no eval define, so the output keeps the
  // native eval and never references the Miniflare binding
  // (the source's own typeof probe is the only mention, and
  // it is not rewritten).
  await build(config);
  const built = fs
    .readdirSync(path.join(root, "dist/worker"))
    .filter((name) => name.endsWith(".js"))
    .map((name) => fs.readFileSync(path.join(root, "dist/worker", name), "utf8"))
    .join("\n");
  assert.match(built, /eval\(/);
  assert.doesNotMatch(built, /__JUNDLE_UNSAFE_EVAL_BINDING__\(/);

  assert.throws(
    () =>
      cloudflare({
        bundles: { worker: true },
        unsafeEvalBinding: "not an identifier",
      }),
    /unsafeEvalBinding for cloudflare must be a valid identifier/,
  );
  assert.throws(
    () => cloudflare({ bundles: { worker: { unsafeEvalBinding: "eval" } } }),
    /unsafeEvalBinding for bundle "worker" must be a valid identifier/,
  );
  assert.throws(
    () => cloudflare({ bundles: { worker: true }, nope: true }),
    /unknown cloudflare option "nope"/,
  );
});

test("missing assets directory does not crash dev", async (t) => {
  const root = makeProject(t, {
    "wrangler.jsonc": wranglerConfig({
      assets: { directory: "./public", binding: "ASSETS" },
    }),
    "src/index.js":
      "export default { fetch(req, env) { return Response.json({ hasAssets: !!env.ASSETS }); } };\n",
  });
  const server = await startDev(t, root, {
    root,
    bundles: { worker: {} },
    plugins: [cloudflare({ bundles: { worker: { persistState: false } } })],
  });
  const response = await server.runners.worker.fetch(
    "./src/index.js",
    new Request("http://localhost/"),
  );
  // Miniflare/Wrangler keep the (empty) ASSETS binding when the
  // directory is missing; dispatch falls through to the Worker.
  assert.deepEqual(await response.json(), { hasAssets: true });
});

test("configuration errors are loud", async (t) => {
  const attempt = (files, config) => {
    const root = makeProject(t, files);
    return dev({ root, bundles: { worker: {} }, ...config }, { port: 0 });
  };
  const index = { "src/index.js": "export default { fetch() { return new Response('ok'); } };\n" };

  await assert.rejects(
    attempt(
      { "wrangler.jsonc": wranglerConfig(), ...index },
      { plugins: [cloudflare({ bundles: { nope: true } })] },
    ),
    /bundle "nope" is configured for cloudflare but does not exist/,
  );
  await assert.rejects(
    attempt(index, { plugins: [cloudflare({ bundles: { worker: true } })] }),
    /no Wrangler config for bundle "worker"/,
  );
  await assert.rejects(
    attempt(
      {
        "wrangler.jsonc": JSON.stringify({
          name: "demo-worker",
          compatibility_date: "2026-01-01",
        }),
        ...index,
      },
      { plugins: [cloudflare({ bundles: { worker: true } })] },
    ),
    /has no "main" and no "assets"/,
  );
  await assert.rejects(
    attempt(
      {
        "wrangler.jsonc": wranglerConfig({ assets: { binding: "ASSETS" } }),
        ...index,
      },
      { plugins: [cloudflare({ bundles: { worker: true } })] },
    ),
    /declares "assets" without a "directory", and no assets bundle is known/,
  );
  await assert.rejects(
    attempt(
      { "wrangler.jsonc": wranglerConfig({ main: "src/nope.js" }), ...index },
      { plugins: [cloudflare({ bundles: { worker: true } })] },
    ),
    /Wrangler "main" for bundle "worker" does not exist/,
  );
  await assert.rejects(
    attempt(
      { "wrangler.jsonc": wranglerConfig(), ...index },
      {
        bundles: { worker: { platform: "browser" } },
        plugins: [cloudflare({ bundles: { worker: true } })],
      },
    ),
    /platform "browser"/,
  );
  await assert.rejects(
    attempt(
      {
        "wrangler.jsonc": JSON.stringify({
          name: "demo-worker",
          main: "src/index.js",
          compatibility_date: "2026-01-01",
        }),
        ...index,
      },
      {
        bundles: { worker: { platform: "node" } },
        plugins: [cloudflare({ bundles: { worker: true } })],
      },
    ),
    /does not set the "nodejs_compat" compatibility flag/,
  );
  await assert.rejects(
    attempt(
      { "wrangler.jsonc": wranglerConfig(), ...index },
      {
        plugins: [
          cloudflare({
            bundles: { worker: { configPath: "./missing/wrangler.jsonc" } },
          }),
        ],
      },
    ),
    /Wrangler config for bundle "worker" does not exist/,
  );
  assert.throws(
    () => cloudflare({ bundles: { worker: { tunnel: { name: "" } } } }),
    /tunnel for bundle "worker" must be true/,
  );
  assert.throws(
    () => cloudflare({ bundles: { worker: { inspector: { port: 70000 } } } }),
    /inspector port for bundle "worker"/,
  );
  assert.throws(() => cloudflare({ bundles: { worker: { nope: true } } }), /unknown option "nope"/);
});

test("explicit neutral platform wins over nodejs_compat, wrangler.toml discovery, TypeScript entry, dynamic imports", async (t) => {
  const root = makeProject(t, {
    "wrangler.toml": [
      'name = "toml-worker"',
      'main = "src/index.ts"',
      'compatibility_date = "2026-01-01"',
      'compatibility_flags = ["nodejs_compat"]',
      "[vars]",
      'FOO = "toml-foo"',
      "",
    ].join("\n"),
    "src/lazy.js": "export const x = 42;\n",
    "src/data.json": '{"y":2}\n',
    "src/index.ts": `
import data from "./data.json";
export default {
  async fetch(req: Request, env: any) {
    const lazy = await import("./lazy.js");
    const spec = "./lazy" + ".js";
    const dynamic = (await import(spec)).x;
    return Response.json({ foo: env.FOO, lazy: lazy.x, dynamic, data });
  },
};
`,
  });
  const server = await startDev(t, root, {
    root,
    bundles: { worker: { platform: "neutral" } },
    plugins: [cloudflare({ bundles: { worker: { persistState: false } } })],
  });
  assert.equal(server.service.graph.bundles.worker.platform, "neutral");
  const response = await server.runners.worker.fetch(
    "./src/index.ts",
    new Request("http://localhost/"),
  );
  assert.deepEqual(await response.json(), {
    foo: "toml-foo",
    lazy: 42,
    dynamic: 42,
    data: { y: 2 },
  });
});

test("assets routing: run_worker_first patterns, html handling, redirects, SPA binding", async (t) => {
  const root = makeProject(t, {
    "wrangler.jsonc": wranglerConfig({
      assets: {
        directory: "./public",
        binding: "ASSETS",
        run_worker_first: ["/api/*", "!/api/public/*"],
        not_found_handling: "single-page-application",
      },
    }),
    "public/index.html": "<h1>root</h1>",
    "public/about.html": "<h1>about</h1>",
    "public/docs/index.html": "<h1>docs</h1>",
    "public/hello.txt": "asset-hello",
    "public/api/y.txt": "api-file",
    "public/api/public/x.txt": "api-public",
    "public/_redirects": "/old /hello.txt 301\n/blog/:slug /posts/:slug 302\n/rewrite /about 200\n",
    "public/secret.txt": "shh",
    "public/.assetsignore": "secret.txt\n",
    "public/_headers": "/hello.txt\n  X-Test: yes\n",
    "static/hello.txt": "from-public-dir",
    "src/index.js": `
export default {
  async fetch(req, env) {
    const url = new URL(req.url);
    if (url.pathname.startsWith("/binding/")) {
      return env.ASSETS.fetch(new Request(new URL(url.pathname.slice(8), req.url)));
    }
    return new Response("worker:" + url.pathname, { status: 418 });
  },
};
`,
  });
  const server = await startDev(t, root, {
    root,
    bundles: { worker: {} },
    plugins: [cloudflare({ bundles: { worker: { persistState: false } } })],
    publicDir: "static",
    configureServer(server) {
      return () => {
        server.use(async (request) => server.runners.worker.fetch("./src/index.js", request));
      };
    },
  });
  const get = (pathname, init) =>
    fetch(`${server.url}${pathname}`, { redirect: "manual", ...init });

  // publicDir (dev-server internal serving) wins over assets.
  assert.equal(await (await get("/hello.txt")).text(), "from-public-dir");
  // Asset hits serve before the Worker; html_handling canonicalizes.
  assert.equal(await (await get("/")).text(), "<h1>root</h1>");
  assert.equal(await (await get("/about")).text(), "<h1>about</h1>");
  let response = await get("/about.html");
  assert.equal(response.status, 307);
  assert.equal(response.headers.get("location"), "/about");
  response = await get("/docs");
  assert.equal(response.status, 307);
  assert.equal(response.headers.get("location"), "/docs/");
  assert.equal(await (await get("/docs/")).text(), "<h1>docs</h1>");
  // Misses run the Worker (not_found_handling is binding-only
  // when a user Worker exists).
  response = await get("/missing");
  assert.equal(response.status, 418);
  assert.equal(await response.text(), "worker:/missing");
  // run_worker_first patterns force the Worker, negations force assets.
  assert.equal((await get("/api/y.txt")).status, 418);
  assert.equal(await (await get("/api/public/x.txt")).text(), "api-public");
  response = await get("/api/public/missing");
  assert.equal(response.status, 404);
  assert.equal(await response.text(), "");
  // _redirects and _headers.
  response = await get("/old");
  assert.equal(response.status, 301);
  assert.equal(response.headers.get("location"), "/hello.txt");
  response = await get("/blog/hello");
  assert.equal(response.status, 302);
  assert.equal(response.headers.get("location"), "/posts/hello");
  // _headers applies through the binding (publicDir shadows
  // /hello.txt on dispatch, so check via the binding route).
  response = await get("/binding/hello.txt");
  assert.equal(response.headers.get("x-test"), "yes");
  assert.ok(response.headers.get("etag"));
  // SPA not_found_handling through the ASSETS binding.
  assert.equal(await (await get("/binding/some/route")).text(), "<h1>root</h1>");
  // 200 rewrites serve the target at the request URL;
  // .assetsignore'd and routing files are never served.
  assert.equal(await (await get("/rewrite")).text(), "<h1>about</h1>");
  assert.equal((await get("/secret.txt")).status, 418);
  assert.equal((await get("/_headers")).status, 418);
  // Non-GET to an existing asset is 405; to a miss, the Worker.
  assert.equal((await get("/about", { method: "POST", body: "x" })).status, 405);
  assert.equal((await get("/missing", { method: "POST", body: "x" })).status, 418);
});

test("assets html_handling modes, run_worker_first true, and no-binding assets", async (t) => {
  const files = (assets) => ({
    "wrangler.jsonc": wranglerConfig({ assets: { directory: "./public", ...assets } }),
    "public/index.html": "<h1>root</h1>",
    "public/about.html": "<h1>about</h1>",
    "public/docs/index.html": "<h1>docs</h1>",
    "src/index.js":
      "export default { fetch(req) { return new Response('worker:' + new URL(req.url).pathname, { status: 418 }); } };\n",
  });
  const run = async (assets) => {
    const root = makeProject(t, files(assets));
    const server = await dev(
      {
        root,
        bundles: { worker: {} },
        plugins: [cloudflare({ bundles: { worker: { persistState: false } } })],
      },
      { port: 0 },
    );
    t.after(() => server.close());
    return async (pathname) => {
      const response = await server.runners.worker.fetch(
        "./src/index.js",
        new Request(`http://localhost${pathname}`),
      );
      return {
        status: response.status,
        location: response.headers.get("location"),
        text: await response.text(),
      };
    };
  };

  // No binding configured: host routing still serves assets
  // (internal helper Worker), html_handling none = exact only.
  let get = await run({ html_handling: "none" });
  assert.equal((await get("/about.html")).text, "<h1>about</h1>");
  assert.equal((await get("/about")).status, 418);
  assert.equal((await get("/")).status, 418);

  get = await run({ binding: "ASSETS", html_handling: "drop-trailing-slash" });
  assert.equal((await get("/docs")).text, "<h1>docs</h1>");
  assert.deepEqual(await get("/docs/"), { status: 307, location: "/docs", text: "" });

  get = await run({ binding: "ASSETS", html_handling: "force-trailing-slash" });
  assert.deepEqual(await get("/about"), { status: 307, location: "/about/", text: "" });
  assert.equal((await get("/about/")).text, "<h1>about</h1>");

  get = await run({ binding: "ASSETS", run_worker_first: true });
  assert.equal((await get("/about")).status, 418);
  assert.equal((await get("/")).status, 418);
});

test("assets routing is per bundle and applies to service bindings", async (t) => {
  const root = makeProject(t, {
    "wrangler.jsonc": wranglerConfig({
      name: "main-worker",
      services: [{ binding: "API", service: "api-worker" }],
    }),
    "workers/api/wrangler.jsonc": JSON.stringify({
      name: "api-worker",
      main: "src/index.js",
      compatibility_date: "2026-01-01",
      assets: { directory: "./public", binding: "ASSETS" },
    }),
    "workers/api/public/hello.txt": "api-asset",
    "src/index.js": `
export default {
  async fetch(req, env) {
    const url = new URL(req.url);
    if (url.pathname === "/svc-asset") return env.API.fetch("http://api/hello.txt");
    return new Response("main:" + url.pathname, { status: 418 });
  },
};
`,
    "workers/api/src/index.js":
      "export default { fetch(req) { return new Response('api:' + new URL(req.url).pathname, { status: 418 }); } };\n",
  });
  const server = await startDev(t, root, {
    root,
    bundles: { worker: {}, api: {} },
    plugins: [
      cloudflare({
        bundles: {
          worker: { persistState: false },
          api: { configPath: "./workers/api/wrangler.jsonc", persistState: false },
        },
      }),
    ],
  });
  // Direct dispatch to the api bundle applies its assets routing.
  const direct = await server.runners.api.fetch(
    "./workers/api/src/index.js",
    new Request("http://localhost/hello.txt"),
  );
  assert.equal(await direct.text(), "api-asset");
  // A service-binding fetch to that Worker gets its assets
  // routing too (Miniflare routes it through the asset router).
  const viaService = await server.runners.worker.fetch(
    "./src/index.js",
    new Request("http://localhost/svc-asset"),
  );
  assert.equal(viaService.status, 200);
  assert.equal(await viaService.text(), "api-asset");
});

test("handlers: DO alarm/RPC, workflow, RPC entrypoint, scheduled, email, tail, waitUntil", async (t) => {
  const root = makeProject(t, {
    "wrangler.jsonc": wranglerConfig({
      name: "main-worker",
      durable_objects: { bindings: [{ name: "DO", class_name: "MyDO" }] },
      migrations: [{ tag: "v1", new_sqlite_classes: ["MyDO"] }],
      workflows: [{ name: "wf", binding: "WF", class_name: "MyWF" }],
      services: [{ binding: "SELF_RPC", service: "main-worker", entrypoint: "Rpc" }],
      tail_consumers: [{ service: "tail-worker" }],
      kv_namespaces: [{ binding: "KV", id: "kv-handlers" }],
      triggers: { crons: ["0 * * * *"] },
    }),
    "workers/tail/wrangler.jsonc": JSON.stringify({
      name: "tail-worker",
      main: "src/index.js",
      compatibility_date: "2026-01-01",
      kv_namespaces: [{ binding: "KV", id: "kv-handlers" }],
    }),
    "workers/tail/src/index.js": `
export default {
  async tail(events, env) {
    await env.KV.put("tail", JSON.stringify(events.map((event) => event.outcome)));
  },
};
`,
    "src/index.js": `
import { DurableObject, WorkerEntrypoint, WorkflowEntrypoint, env } from "cloudflare:workers";

export class MyDO extends DurableObject {
  async alarm() { await this.ctx.storage.put("alarmed", "yes"); }
  async setAlarm() { await this.ctx.storage.setAlarm(Date.now() + 200); return "set"; }
  async alarmState() { return (await this.ctx.storage.get("alarmed")) ?? "no"; }
  async rpcAdd(a, b) { return a + b; }
}

export class MyWF extends WorkflowEntrypoint {
  async run(event, step) {
    const value = await step.do("compute", async () => event.payload.n * 2);
    await env.KV.put("wf-result", String(value));
    return { value };
  }
}

export class Rpc extends WorkerEntrypoint {
  async greet(name) { return "hello " + name + " props=" + JSON.stringify(this.ctx.props ?? null); }
  async fetch(req) { return new Response("rpc-fetch:" + new URL(req.url).pathname); }
}

export default {
  async fetch(req, env2, ctx) {
    const url = new URL(req.url);
    const stub = env.DO.get(env.DO.idFromName("x"));
    if (url.pathname === "/do-rpc") return Response.json({ sum: await stub.rpcAdd(2, 3) });
    if (url.pathname === "/do-alarm-set") return new Response(await stub.setAlarm());
    if (url.pathname === "/do-alarm-get") return new Response(await stub.alarmState());
    if (url.pathname === "/wf-create") {
      const instance = await env.WF.create({ params: { n: 21 } });
      return Response.json({ id: instance.id });
    }
    if (url.pathname === "/kv") return new Response((await env.KV.get(url.searchParams.get("key"))) ?? "");
    if (url.pathname === "/svc-rpc") return new Response(await env.SELF_RPC.greet("world"));
    if (url.pathname === "/svc-fetch") return env.SELF_RPC.fetch(req);
    if (url.pathname === "/ctx-exports") {
      return new Response(await ctx.exports.Rpc({ props: { p: 1 } }).greet("ctx"));
    }
    if (url.pathname === "/waituntil") {
      ctx.waitUntil((async () => {
        await new Promise((resolve) => setTimeout(resolve, 100));
        await env.KV.put("waited", "yes");
      })());
      return new Response("ok");
    }
    return new Response("main:" + url.pathname);
  },
  async scheduled(controller, env2) {
    await env2.KV.put("scheduled", controller.cron + ":" + controller.scheduledTime);
  },
  async email(message, env2) {
    const raw = await new Response(message.raw).text();
    await env2.KV.put(
      "email",
      message.from + "->" + message.to + ":" + message.headers.get("subject") + ":" + raw.includes("body text"),
    );
  },
};
`,
  });
  const server = await startDev(t, root, {
    root,
    bundles: { worker: {}, tail: {} },
    plugins: [
      cloudflare({
        bundles: {
          worker: { persistState: false },
          tail: { configPath: "./workers/tail/wrangler.jsonc", persistState: false },
        },
      }),
    ],
  });
  const runner = server.runners.worker;
  const get = async (pathname) =>
    (await runner.fetch("./src/index.js", new Request(`http://localhost${pathname}`))).text();
  const kv = (key) => get(`/kv?key=${key}`);

  assert.deepEqual(JSON.parse(await get("/do-rpc")), { sum: 5 });
  assert.equal(await get("/do-alarm-set"), "set");
  assert.equal(
    await poll(async () => ((await get("/do-alarm-get")) === "yes" ? "yes" : null)),
    "yes",
  );

  const created = JSON.parse(await get("/wf-create"));
  assert.ok(created.id);
  assert.equal(await poll(async () => (await kv("wf-result")) || null), "42");

  assert.equal(await get("/svc-rpc"), "hello world props={}");
  assert.equal(await get("/svc-fetch"), "rpc-fetch:/svc-fetch");
  assert.equal(await get("/ctx-exports"), 'hello ctx props={"p":1}');

  assert.equal(await get("/waituntil"), "ok");
  assert.equal(await poll(async () => (await kv("waited")) || null), "yes");

  const scheduled = await runner.scheduled("./src/index.js", {
    cron: "0 * * * *",
    scheduledTime: 1234567890,
  });
  assert.equal(scheduled.outcome, "ok");
  assert.equal(await kv("scheduled"), "0 * * * *:1234567890");

  await runner.email("./src/index.js", {
    from: "a@example.com",
    to: "b@example.com",
    raw: "Subject: hi\r\n\r\nbody text",
    headers: { subject: "hi" },
  });
  assert.equal(await kv("email"), "a@example.com->b@example.com:hi:true");

  // Tail consumer received the main Worker's events.
  const tail = await poll(async () => (await kv("tail")) || null, 10000);
  assert.ok(tail && JSON.parse(tail).includes("ok"), `tail events: ${tail}`);
});

test("bindings breadth: R2, D1, JSON vars, dynamic cloudflare: import", async (t) => {
  const root = makeProject(t, {
    "wrangler.jsonc": wranglerConfig({
      vars: { CONFIG: { nested: [1, 2], flag: true } },
      r2_buckets: [{ binding: "BUCKET", bucket_name: "bucket1" }],
      d1_databases: [
        {
          binding: "DB",
          database_name: "db1",
          database_id: "00000000-0000-0000-0000-000000000000",
        },
      ],
    }),
    ".dev.vars": "SECRET=s3cr3t\n",
    "src/index.js": `
export default {
  async fetch(req, env) {
    const url = new URL(req.url);
    if (url.pathname === "/r2") {
      await env.BUCKET.put("key", "r2-value");
      const object = await env.BUCKET.get("key");
      return new Response(await object.text());
    }
    if (url.pathname === "/d1") {
      await env.DB.prepare("CREATE TABLE IF NOT EXISTS t (v TEXT)").run();
      await env.DB.prepare("INSERT INTO t VALUES (?)").bind("d1-value").run();
      const row = await env.DB.prepare("SELECT v FROM t LIMIT 1").first();
      return new Response(row.v);
    }
    if (url.pathname === "/vars") {
      return Response.json({ config: env.CONFIG, secret: env.SECRET });
    }
    if (url.pathname === "/dynamic") {
      const workers = await import("cloudflare:workers");
      return Response.json({ hasEnv: typeof workers.env === "object" });
    }
    return new Response("ok");
  },
};
`,
  });
  const server = await startDev(t, root, {
    root,
    bundles: { worker: {} },
    plugins: [cloudflare({ bundles: { worker: { persistState: false } } })],
  });
  const get = async (pathname) =>
    server.runners.worker.fetch("./src/index.js", new Request(`http://localhost${pathname}`));
  assert.equal(await (await get("/r2")).text(), "r2-value");
  assert.equal(await (await get("/d1")).text(), "d1-value");
  assert.deepEqual(await (await get("/vars")).json(), {
    config: { nested: [1, 2], flag: true },
    secret: "s3cr3t",
  });
  assert.deepEqual(await (await get("/dynamic")).json(), { hasEnv: true });
});

test("queue trigger ownership: only the current generation consumes, alt entries do not", async (t) => {
  const root = makeProject(t, {
    "wrangler.jsonc": wranglerConfig({
      kv_namespaces: [{ binding: "KV", id: "kv-queue-owner" }],
      queues: {
        producers: [{ binding: "Q", queue: "q1" }],
        consumers: [{ queue: "q1" }],
      },
      triggers: { crons: ["0 * * * *"] },
    }),
    "src/msg.js": 'export const version = "v1";\n',
    "src/alt.js": `
export default {
  fetch() { return new Response("alt"); },
  async scheduled(controller, env) { await env.KV.put("alt-scheduled", "yes"); },
};
`,
    "src/index.js": `
import { version } from "./msg.js";
export default {
  async fetch(req, env) {
    const url = new URL(req.url);
    if (url.pathname === "/send") { await env.Q.send({ n: 1 }); return new Response("sent"); }
    if (url.pathname === "/log") return new Response((await env.KV.get("log")) ?? "");
    if (url.pathname === "/alt-scheduled") return new Response((await env.KV.get("alt-scheduled")) ?? "");
    return new Response(version);
  },
  async queue(batch, env) {
    const log = ((await env.KV.get("log")) ?? "") + version + ":" + batch.messages.length + ";";
    await env.KV.put("log", log);
    for (const message of batch.messages) message.ack();
  },
  async scheduled() {},
};
`,
  });
  const server = await startDev(t, root, {
    root,
    bundles: { worker: {} },
    plugins: [cloudflare({ bundles: { worker: true } })],
  });
  const runner = server.runners.worker;
  const get = async (pathname, entry = "./src/index.js") =>
    (await runner.fetch(entry, new Request(`http://localhost${pathname}`))).text();

  assert.equal(await get("/send"), "sent");
  assert.equal(await poll(async () => (await get("/log")) || null), "v1:1;");

  // New generation: the retained v1 instance must not consume
  // (its queue gate forwards to the current instance).
  fs.writeFileSync(path.join(root, "src/msg.js"), 'export const version = "v2";\n');
  await server.service.invalidate([path.join(root, "src/msg.js")]);
  assert.equal(await get("/"), "v2");
  assert.equal(await get("/send"), "sent");
  assert.equal(
    await poll(async () => {
      const log = await get("/log");
      return log === "v1:1;v2:1;" ? log : null;
    }, 10000),
    "v1:1;v2:1;",
  );

  // Alternate-entry instance has no queue consumer; the
  // default instance still consumes exactly once. Manual
  // scheduled dispatch to the alt entry still runs (only
  // cron-triggered firings are gated to the owner).
  assert.equal(await get("/", "./src/alt.js"), "alt");
  await runner.scheduled("./src/alt.js", { cron: "0 * * * *" });
  assert.equal(await poll(async () => (await get("/alt-scheduled")) || null), "yes");
  assert.equal(await get("/send"), "sent");
  assert.equal(
    await poll(async () => {
      const log = await get("/log");
      return log === "v1:1;v2:1;v2:1;" ? log : null;
    }, 10000),
    "v1:1;v2:1;v2:1;",
  );
});

test("remote bindings: missing auth and disabled remote are loud, local fallback works", async (t) => {
  // Isolate from any real Cloudflare auth in the environment.
  const saved = {};
  for (const key of ["CLOUDFLARE_API_TOKEN", "CLOUDFLARE_ACCOUNT_ID", "HOME", "XDG_CONFIG_HOME"]) {
    saved[key] = process.env[key];
  }
  const fakeHome = fs.mkdtempSync(path.join(os.tmpdir(), "jundle-cloudflare-home-"));
  t.after(() => {
    fs.rmSync(fakeHome, { recursive: true, force: true });
    for (const [key, value] of Object.entries(saved)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  });
  delete process.env.CLOUDFLARE_API_TOKEN;
  delete process.env.CLOUDFLARE_ACCOUNT_ID;
  process.env.HOME = fakeHome;
  process.env.XDG_CONFIG_HOME = fakeHome;

  const aiFiles = {
    "wrangler.jsonc": wranglerConfig({ ai: { binding: "AI" } }),
    "src/index.js": "export default { fetch() { return new Response('ok'); } };\n",
  };

  // AI always accesses remote resources: with remote bindings
  // enabled (the default) and no auth, startup fails loudly.
  {
    const root = makeProject(t, aiFiles);
    const server = await startDev(t, root, {
      root,
      bundles: { worker: {} },
      plugins: [cloudflare({ bundles: { worker: { persistState: false } } })],
    });
    await assert.rejects(
      server.runners.worker.fetch("./src/index.js", new Request("http://localhost/")),
      /remote bindings|CLOUDFLARE_API_TOKEN/i,
    );
  }

  // With remote bindings disabled, a binding with no local
  // simulator is a loud error naming it, not a silent stub.
  {
    const root = makeProject(t, aiFiles);
    const server = await startDev(t, root, {
      root,
      bundles: { worker: {} },
      plugins: [
        cloudflare({
          bundles: { worker: { persistState: false, remoteBindings: false } },
        }),
      ],
    });
    await assert.rejects(
      server.runners.worker.fetch("./src/index.js", new Request("http://localhost/")),
      /AI \(ai\).*no local simulator|no local simulator.*AI \(ai\)/s,
    );
  }

  // Per-binding remote: true with remote bindings disabled
  // runs the local simulator (wrangler dev --local semantics).
  {
    const root = makeProject(t, {
      "wrangler.jsonc": wranglerConfig({
        kv_namespaces: [{ binding: "KV", id: "kv-remote", remote: true }],
      }),
      "src/index.js": `
export default {
  async fetch(req, env) {
    await env.KV.put("k", "local-value");
    return new Response(await env.KV.get("k"));
  },
};
`,
    });
    const server = await startDev(t, root, {
      root,
      bundles: { worker: {} },
      plugins: [
        cloudflare({
          bundles: { worker: { persistState: false, remoteBindings: false } },
        }),
      ],
    });
    const response = await server.runners.worker.fetch(
      "./src/index.js",
      new Request("http://localhost/"),
    );
    assert.equal(await response.text(), "local-value");
  }
});

test("watching wrangler config, .dev.vars, and _redirects edits invalidates", async (t) => {
  const root = makeProject(t, {
    "wrangler.jsonc": wranglerConfig({
      vars: { FOO: "one" },
      assets: { directory: "./public", binding: "ASSETS" },
    }),
    ".dev.vars": "SECRET=first\n",
    "public/hello.txt": "asset-hello",
    "public/_redirects": "/old /hello.txt 301\n",
    "src/index.js": `
export default {
  fetch(req, env) { return Response.json({ foo: env.FOO, secret: env.SECRET }); },
};
`,
  });
  const server = await startDev(t, root, {
    root,
    bundles: { worker: {} },
    plugins: [cloudflare({ bundles: { worker: { persistState: false } } })],
  });
  const get = async () =>
    (await server.runners.worker.fetch("./src/index.js", new Request("http://localhost/"))).json();
  assert.deepEqual(await get(), { foo: "one", secret: "first" });

  fs.writeFileSync(path.join(root, ".dev.vars"), "SECRET=second\n");
  assert.deepEqual(
    await poll(async () => {
      const body = await get();
      return body.secret === "second" ? body : null;
    }, 10000),
    { foo: "one", secret: "second" },
  );

  fs.writeFileSync(
    path.join(root, "wrangler.jsonc"),
    wranglerConfig({
      vars: { FOO: "two" },
      assets: { directory: "./public", binding: "ASSETS" },
    }),
  );
  assert.deepEqual(
    await poll(async () => {
      const body = await get();
      return body.foo === "two" ? body : null;
    }, 10000),
    { foo: "two", secret: "second" },
  );

  const redirectStatus = async () =>
    (
      await server.runners.worker.fetch(
        "./src/index.js",
        new Request("http://localhost/old", { redirect: "manual" }),
      )
    ).status;
  assert.equal(await redirectStatus(), 301);
  fs.writeFileSync(path.join(root, "public/_redirects"), "/old /hello.txt 302\n");
  assert.equal(await poll(async () => ((await redirectStatus()) === 302 ? 302 : null), 10000), 302);
});

test("cloudflare:* imports outside a Workers bundle fail loudly", async (t) => {
  const root = makeProject(t, {
    "wrangler.jsonc": wranglerConfig(),
    "src/index.js": "export default { fetch() { return new Response('ok'); } };\n",
    "src/client.js": 'import { env } from "cloudflare:workers";\nexport const value = env;\n',
  });
  await assert.rejects(
    build({
      root,
      bundles: {
        worker: {},
        browser: { platform: "browser", entries: ["./src/client.js"] },
      },
      plugins: [cloudflare({ bundles: { worker: true } })],
    }),
    /cloudflare:workers/,
  );
});

test("class default export (WorkerEntrypoint) is preserved with gated handlers", async (t) => {
  const root = makeProject(t, {
    "wrangler.jsonc": wranglerConfig({
      kv_namespaces: [{ binding: "KV", id: "kv-class-default" }],
      triggers: { crons: ["0 * * * *"] },
    }),
    "src/index.js": `
import { WorkerEntrypoint } from "cloudflare:workers";
export class Rpc extends WorkerEntrypoint {
  async greet() { return "rpc"; }
}
export default class Main extends WorkerEntrypoint {
  async fetch(req) {
    const url = new URL(req.url);
    if (url.pathname === "/kv") return new Response((await this.env.KV.get("scheduled")) ?? "");
    if (url.pathname === "/rpc") return new Response(await this.ctx.exports.Rpc({ props: {} }).greet());
    return new Response("class-main:" + url.pathname);
  }
  async scheduled(controller) {
    await this.env.KV.put("scheduled", controller.cron);
  }
}
`,
  });
  const server = await startDev(t, root, {
    root,
    bundles: { worker: {} },
    plugins: [cloudflare({ bundles: { worker: { persistState: false } } })],
  });
  const runner = server.runners.worker;
  const get = async (pathname) =>
    (await runner.fetch("./src/index.js", new Request(`http://localhost${pathname}`))).text();
  assert.equal(await get("/"), "class-main:/");
  assert.equal(await get("/rpc"), "rpc");
  await runner.scheduled("./src/index.js", { cron: "0 * * * *" });
  assert.equal(await get("/kv"), "0 * * * *");
});

test("missing assets directory recovers when created", async (t) => {
  const root = makeProject(t, {
    "wrangler.jsonc": wranglerConfig({
      assets: { directory: "./public", binding: "ASSETS" },
    }),
    "src/index.js":
      "export default { fetch(req) { return new Response('worker:' + new URL(req.url).pathname, { status: 418 }); } };\n",
  });
  const server = await startDev(t, root, {
    root,
    bundles: { worker: {} },
    plugins: [cloudflare({ bundles: { worker: { persistState: false } } })],
  });
  const get = async (pathname) =>
    server.runners.worker.fetch("./src/index.js", new Request(`http://localhost${pathname}`));
  assert.equal((await get("/hello.txt")).status, 418);
  fs.mkdirSync(path.join(root, "public"), { recursive: true });
  fs.writeFileSync(path.join(root, "public/hello.txt"), "asset-hello");
  assert.equal(
    await poll(async () => {
      const response = await get("/hello.txt");
      const text = await response.text();
      return text === "asset-hello" ? text : null;
    }, 10000),
    "asset-hello",
  );
});

test("watch mode rebuilds on wrangler config edits", async (t) => {
  const root = makeProject(t, {
    "wrangler.jsonc": wranglerConfig({ define: { __FOO__: '"one"' } }),
    "src/index.js": "export default { fetch() { return new Response(__FOO__); } };\n",
  });
  let builds = 0;
  const watcher = await watch(
    {
      root,
      bundles: { worker: { outDir: "dist" } },
      plugins: [cloudflare({ bundles: { worker: true } })],
    },
    {
      onBuild(error) {
        if (!error) builds++;
      },
    },
  );
  t.after(() => watcher.close());
  const output = () => {
    const dir = path.join(root, "dist");
    if (!fs.existsSync(dir)) return "";
    return fs
      .readdirSync(dir)
      .filter((file) => file.endsWith(".js"))
      .map((file) => fs.readFileSync(path.join(dir, file), "utf8"))
      .join("\n");
  };
  assert.ok(await poll(async () => (output().includes('"one"') ? true : null), 10000));
  fs.writeFileSync(
    path.join(root, "wrangler.jsonc"),
    wranglerConfig({ define: { __FOO__: '"two"' } }),
  );
  assert.ok(await poll(async () => (output().includes('"two"') ? true : null), 10000));
  assert.ok(builds >= 2);
  // buildEnd runs on watch rebuilds too: the generated
  // output config points at a built chunk that exists.
  const outputConfig = JSON.parse(fs.readFileSync(path.join(root, "dist/wrangler.json"), "utf8"));
  assert.ok(fs.existsSync(path.join(root, "dist", outputConfig.main)));
  // Built chunk imports beside main resolve under wrangler:
  // additional modules are collected by rule and keep their
  // file names.
  assert.equal(outputConfig.no_bundle, true);
  assert.equal(outputConfig.find_additional_modules, true);
  assert.equal(outputConfig.preserve_file_names, true);
  assert.deepEqual(outputConfig.rules, [{ type: "ESModule", globs: ["**/*.js"] }]);
  // The deploy redirect beside the input config names the
  // generated config, relative to the redirect file.
  assert.deepEqual(
    JSON.parse(fs.readFileSync(path.join(root, ".wrangler/deploy/config.json"), "utf8")),
    { configPath: "../../dist/wrangler.json" },
  );
});

test("build output config supplies assets directory and deploy redirect", async (t) => {
  const root = makeProject(t, {
    "wrangler.jsonc": JSON.stringify({
      name: "api-worker",
      main: "src/api.js",
      compatibility_date: "2026-01-01",
      compatibility_flags: ["nodejs_compat"],
      upload_source_maps: true,
      vars: { FOO: "prod" },
      kv_namespaces: [{ binding: "KV", id: "kv-preview" }],
      services: [{ binding: "OTHER", service: "other-worker" }],
      assets: { binding: "ASSETS", run_worker_first: ["/api/*"] },
      env: {
        staging: {
          vars: { FOO: "staging" },
          kv_namespaces: [{ binding: "KV", id: "kv-preview" }],
          services: [{ binding: "OTHER", service: "other-worker" }],
          assets: { binding: "ASSETS", run_worker_first: ["/api/*"] },
        },
      },
    }),
    "wrangler-other.jsonc": JSON.stringify({
      name: "other-worker",
      main: "src/other.js",
      compatibility_date: "2026-01-01",
      compatibility_flags: ["nodejs_compat"],
    }),
    "public/hello.txt": "static-hello",
    "src/api.js": `
export default {
  async fetch(req, env) {
    const url = new URL(req.url);
    if (url.pathname === "/kv") {
      await env.KV.put("k", "v");
      return new Response(await env.KV.get("k"));
    }
    if (url.pathname === "/other") return env.OTHER.fetch(req);
    return Response.json({ foo: env.FOO });
  },
};
`,
    "src/other.js": "export default { fetch() { return new Response('other:' + 'ok'); } };\n",
    "src/client.js": 'console.log("client");\n',
  });
  // Wrangler resolves from the project root (peer dependency).
  fs.mkdirSync(path.join(root, "node_modules"), { recursive: true });
  fs.symlinkSync(
    new URL("../packages/jundle-cloudflare/node_modules/wrangler", import.meta.url).pathname,
    path.join(root, "node_modules/wrangler"),
  );
  const config = {
    root,
    clientBundle: "browser",
    bundles: {
      api: {},
      other: {},
      browser: { platform: "browser", entries: ["./src/client.js"] },
    },
    plugins: [
      cloudflare({
        bundles: {
          api: { environment: "staging", persistState: false, logRequests: true },
          other: { configPath: "./wrangler-other.jsonc", persistState: false },
        },
      }),
    ],
  };
  const inputBefore = fs.readFileSync(path.join(root, "wrangler.jsonc"), "utf8");
  await build(config);
  assert.equal(fs.readFileSync(path.join(root, "wrangler.jsonc"), "utf8"), inputBefore);
  const outputConfig = JSON.parse(
    fs.readFileSync(path.join(root, "dist/api/wrangler.json"), "utf8"),
  );
  // Named environment flattened: merged vars, suffixed name, no env block.
  assert.equal(outputConfig.name, "api-worker-staging");
  assert.equal(outputConfig.vars.FOO, "staging");
  assert.equal(outputConfig.env, undefined);
  assert.equal(outputConfig.upload_source_maps, true);
  assert.deepEqual(outputConfig.assets, {
    binding: "ASSETS",
    run_worker_first: ["/api/*"],
    directory: "../browser",
  });
  const mainFile = path.join(root, "dist/api", outputConfig.main);
  assert.ok(fs.existsSync(mainFile), `built entry chunk exists: ${mainFile}`);
  assert.ok(fs.existsSync(`${mainFile}.map`), "source map emitted for upload");
  // One deploy redirect per config directory: api's config
  // is the wrangler.jsonc Wrangler discovers at the root, so
  // plain `wrangler dev`/`deploy` there use its generated
  // config; other (custom config name, same directory) does
  // not steal the redirect.
  assert.deepEqual(
    JSON.parse(fs.readFileSync(path.join(root, ".wrangler/deploy/config.json"), "utf8")),
    { configPath: "../../dist/api/wrangler.json" },
  );
});

test("build without assets config synthesizes an assets binding for the clientBundle output", async (t) => {
  const root = makeProject(t, {
    "wrangler.jsonc": JSON.stringify({
      name: "no-assets-worker",
      main: "src/index.js",
      compatibility_date: "2026-01-01",
      compatibility_flags: ["nodejs_compat"],
    }),
    "src/index.js": "export default { fetch() { return new Response('ok'); } };\n",
    "src/client.js": 'console.log("client");\n',
  });
  await build({
    root,
    clientBundle: "browser",
    bundles: {
      worker: {},
      browser: { platform: "browser", entries: ["./src/client.js"] },
    },
    plugins: [cloudflare({ bundles: { worker: { persistState: false } } })],
  });
  const outputConfig = JSON.parse(
    fs.readFileSync(path.join(root, "dist/worker/wrangler.json"), "utf8"),
  );
  assert.deepEqual(outputConfig.assets, { binding: "ASSETS", directory: "../browser" });
  assert.deepEqual(
    JSON.parse(fs.readFileSync(path.join(root, ".wrangler/deploy/config.json"), "utf8")),
    { configPath: "../../dist/worker/wrangler.json" },
  );
});

test("build with a configured assets directory copies it into the clientBundle output", async (t) => {
  const root = makeProject(t, {
    "wrangler.jsonc": JSON.stringify({
      name: "dir-worker",
      main: "src/index.js",
      compatibility_date: "2026-01-01",
      compatibility_flags: ["nodejs_compat"],
      assets: { directory: "./public", binding: "ASSETS", run_worker_first: ["/api/*"] },
    }),
    "public/hello.txt": "static-hello",
    "public/sub/nested.txt": "nested",
    "src/index.js": "export default { fetch() { return new Response('ok'); } };\n",
    "src/client.js": 'console.log("client");\n',
  });
  await build({
    root,
    clientBundle: "browser",
    bundles: {
      worker: {},
      browser: { platform: "browser", entries: ["./src/client.js"] },
    },
    plugins: [cloudflare({ bundles: { worker: { persistState: false } } })],
  });
  const outputConfig = JSON.parse(
    fs.readFileSync(path.join(root, "dist/worker/wrangler.json"), "utf8"),
  );
  assert.deepEqual(outputConfig.assets, {
    binding: "ASSETS",
    run_worker_first: ["/api/*"],
    directory: "../browser",
  });
  assert.equal(fs.readFileSync(path.join(root, "dist/browser/hello.txt"), "utf8"), "static-hello");
  assert.equal(fs.readFileSync(path.join(root, "dist/browser/sub/nested.txt"), "utf8"), "nested");
  // The built client entry is fingerprinted, so it never
  // collides with a copied public file of the same source
  // name; the copy is additive.
  assert.ok(
    fs.readdirSync(path.join(root, "dist/browser")).some((file) => file.startsWith("client-")),
    "built client entry present alongside copied files",
  );
});

test("deploy redirect per config directory, including a lone custom config name", async (t) => {
  const worker = (name) =>
    JSON.stringify({
      name,
      main: "src/index.js",
      compatibility_date: "2026-01-01",
      compatibility_flags: ["nodejs_compat"],
    });
  const entry = "export default { fetch() { return new Response('ok'); } };\n";
  const root = makeProject(t, {
    "wrangler.jsonc": worker("main-worker"),
    "src/index.js": entry,
    "workers/api/wrangler.jsonc": worker("api-worker"),
    "workers/api/src/index.js": entry,
    "workers/custom/custom.jsonc": worker("custom-worker"),
    "workers/custom/src/index.js": entry,
  });
  await build({
    root,
    bundles: { worker: {}, api: {}, custom: {} },
    plugins: [
      cloudflare({
        bundles: {
          worker: true,
          api: { configPath: "./workers/api/wrangler.jsonc" },
          custom: { configPath: "./workers/custom/custom.jsonc" },
        },
      }),
    ],
  });
  const redirect = (dir) =>
    JSON.parse(fs.readFileSync(path.join(root, dir, ".wrangler/deploy/config.json"), "utf8"));
  assert.deepEqual(redirect("."), { configPath: "../../dist/worker/wrangler.json" });
  assert.deepEqual(redirect("workers/api"), {
    configPath: "../../../../dist/api/wrangler.json",
  });
  assert.deepEqual(redirect("workers/custom"), {
    configPath: "../../../../dist/custom/wrangler.json",
  });
  // Each redirect resolves to a generated config that exists.
  for (const dir of [".", "workers/api", "workers/custom"]) {
    const target = path.resolve(root, dir, ".wrangler/deploy", redirect(dir).configPath);
    assert.ok(fs.existsSync(target), `redirect target exists: ${target}`);
  }
});

test("two bundles sharing one Wrangler config fail instead of an ambiguous redirect", async (t) => {
  const root = makeProject(t, {
    "wrangler.jsonc": wranglerConfig(),
    "src/index.js": "export default { fetch() { return new Response('ok'); } };\n",
  });
  await assert.rejects(
    build({
      root,
      bundles: { one: {}, two: {} },
      plugins: [cloudflare({ bundles: { one: true, two: true } })],
    }),
    /share the Wrangler config.*cannot name both/,
  );
});

test("inspector proxy, /__debug, connect handler, and worker logs in dev", async (t) => {
  const connectPort = 20000 + Math.floor(Math.random() * 20000);
  const root = makeProject(t, {
    "wrangler.jsonc": wranglerConfig({
      connect: [{ protocol: "tcp", port: connectPort }],
      observability: { enabled: true },
    }),
    "src/index.js": `
export default {
  fetch() {
    console.log("worker-log-line");
    return new Response("v1");
  },
  async connect(socket) {
    await socket.readable.pipeTo(socket.writable);
  },
};
`,
  });
  const server = await startDev(t, root, {
    root,
    bundles: { worker: {} },
    plugins: [
      cloudflare({
        bundles: { worker: { persistState: false, inspector: { port: 0 } } },
      }),
    ],
    configureServer(devServer) {
      return () => {
        devServer.use((request) => devServer.runners.worker.fetch("./src/index.js", request));
      };
    },
  });
  const logs = [];
  const originalLog = console.log;
  console.log = (...args) => logs.push(args.join(" "));
  try {
    assert.equal(await (await fetch(`${server.url}/`)).text(), "v1");
  } finally {
    console.log = originalLog;
  }
  assert.ok(
    await poll(async () => (logs.includes("worker-log-line") ? true : null)),
    "worker console.log surfaces on the host console",
  );

  const debugPage = await fetch(`${server.url}/__debug`);
  assert.equal(debugPage.status, 200);
  const debugHtml = await debugPage.text();
  assert.match(debugHtml, /DevTools/);
  const wsMatch = /ws:\/\/(?:127\.0\.0\.1|localhost):(\d+)\/demo-worker/.exec(debugHtml);
  assert.ok(wsMatch, `inspector ws URL in /__debug page: ${debugHtml}`);
  const inspectorPort = wsMatch[1];
  const targets = await (await fetch(`http://127.0.0.1:${inspectorPort}/json/list`)).json();
  assert.ok(targets.some((target) => target.webSocketDebuggerUrl.endsWith("/demo-worker")));
  assert.equal((await fetch(`${server.url}/__debug/worker`)).status, 200);
  assert.equal((await fetch(`${server.url}/__debug/nope`)).status, 404);

  const socket = await server.runners.worker.connect("./src/index.js");
  const echoed = new Promise((resolve) => socket.once("data", (data) => resolve(data.toString())));
  socket.write("ping-connect");
  assert.equal(await echoed, "ping-connect");
  socket.destroy();

  // Edit: new generation serves new code and the same
  // inspector proxy port retargets to it.
  fs.writeFileSync(
    path.join(root, "src/index.js"),
    "export default { fetch() { return new Response('v2'); } };\n",
  );
  assert.equal(
    await poll(async () => {
      const text = await (await fetch(`${server.url}/`)).text();
      return text === "v2" ? text : null;
    }, 10000),
    "v2",
  );
  const targetsAfter = await (await fetch(`http://127.0.0.1:${inspectorPort}/json/list`)).json();
  assert.ok(targetsAfter.some((target) => target.webSocketDebuggerUrl.endsWith("/demo-worker")));
});

test("inspector: false disables /__debug", async (t) => {
  const root = makeProject(t, {
    "wrangler.jsonc": wranglerConfig(),
    "src/index.js": "export default { fetch() { return new Response('ok'); } };\n",
  });
  const server = await startDev(t, root, {
    root,
    bundles: { worker: {} },
    plugins: [cloudflare({ bundles: { worker: { persistState: false, inspector: false } } })],
    configureServer(devServer) {
      return () => {
        devServer.use((request) => devServer.runners.worker.fetch("./src/index.js", request));
      };
    },
  });
  assert.equal((await fetch(`${server.url}/__debug`)).status, 404);
  assert.equal(await (await fetch(`${server.url}/`)).text(), "ok");
});

test("assets-only Worker in dev and build output", async (t) => {
  const root = makeProject(t, {
    "wrangler.jsonc": JSON.stringify({
      name: "assets-only",
      compatibility_date: "2026-01-01",
      assets: {
        directory: "./public",
        not_found_handling: "single-page-application",
      },
    }),
    "public/hello.txt": "asset-hello",
    "public/index.html": "<h1>spa</h1>",
  });
  const config = {
    root,
    bundles: { worker: {} },
    plugins: [cloudflare({ bundles: { worker: { persistState: false } } })],
  };
  const server = await startDev(t, root, config);
  const get = (pathname) =>
    server.runners.worker.fetch("./src/index.js", new Request(`http://localhost${pathname}`));
  assert.equal(await (await get("/hello.txt")).text(), "asset-hello");
  assert.equal(await (await get("/some/spa/route")).text(), "<h1>spa</h1>");
  await server.close();

  await build(config);
  const outputConfig = JSON.parse(
    fs.readFileSync(path.join(root, "dist/worker/wrangler.json"), "utf8"),
  );
  assert.equal(outputConfig.main, undefined);
  assert.equal(outputConfig.assets.directory, "../../public");
  assert.deepEqual(
    JSON.parse(fs.readFileSync(path.join(root, ".wrangler/deploy/config.json"), "utf8")),
    { configPath: "../../dist/worker/wrangler.json" },
  );
});

test("tunnel: missing cloudflared is loud, quick tunnel URL is parsed", async (t) => {
  const root = makeProject(t, {
    "wrangler.jsonc": wranglerConfig(),
    "src/index.js": "export default { fetch() { return new Response('ok'); } };\n",
  });
  const savedPath = process.env.PATH;
  const savedCloudflared = process.env.CLOUDFLARED_PATH;
  t.after(() => {
    process.env.PATH = savedPath;
    if (savedCloudflared === undefined) delete process.env.CLOUDFLARED_PATH;
    else process.env.CLOUDFLARED_PATH = savedCloudflared;
  });
  const config = {
    root,
    bundles: { worker: {} },
    plugins: [cloudflare({ bundles: { worker: { persistState: false, tunnel: true } } })],
  };
  process.env.PATH = root;
  delete process.env.CLOUDFLARED_PATH;
  await assert.rejects(dev(config, { port: 0 }), /cloudflared.*not found/);

  const argsFile = path.join(root, "cloudflared-args.txt");
  const fake = path.join(root, "cloudflared");
  fs.writeFileSync(
    fake,
    `#!${process.execPath}\n` +
      `import fs from "node:fs"; fs.writeFileSync(${JSON.stringify(argsFile)}, process.argv.slice(2).join(" "));\n` +
      `console.error("https://fake-words.trycloudflare.com");\n` +
      `setInterval(() => {}, 1000);\n`,
  );
  fs.chmodSync(fake, 0o755);
  process.env.CLOUDFLARED_PATH = fake;
  const logs = [];
  const originalLog = console.log;
  console.log = (...args) => logs.push(args.join(" "));
  let server;
  try {
    server = await startDev(t, root, config);
    assert.ok(
      await poll(
        async () =>
          logs.some((line) => line.includes("https://fake-words.trycloudflare.com")) ? true : null,
        10000,
      ),
      `tunnel URL logged: ${logs.join("\n")}`,
    );
  } finally {
    console.log = originalLog;
  }
  assert.match(fs.readFileSync(argsFile, "utf8"), /tunnel --no-autoupdate --url http:\/\//);
  await server.close();
});

test("repeated client asset requests, revalidation, and HEAD all succeed in dev", async (t) => {
  const root = makeProject(t, {
    ...basicFiles,
    "public/client.js": 'console.log("client");\n',
  });
  const server = await startDev(t, root, basicConfig(root));

  let etag;
  for (let i = 0; i < 10; i++) {
    const response = await fetch(`${server.url}/client.js`);
    assert.equal(response.status, 200);
    assert.match(await response.text(), /console\.log\("client"\)/);
    etag ??= response.headers.get("etag");
  }
  assert.ok(etag, "asset response carries an etag");

  // Browser revalidation: 304s (and HEAD) have no body, and
  // Miniflare's cross-realm Response must still reach the
  // dev handler chain as a host Response, not a 500.
  for (let i = 0; i < 3; i++) {
    const revalidated = await fetch(`${server.url}/client.js`, {
      headers: { "if-none-match": etag },
    });
    assert.equal(revalidated.status, 304);
    await revalidated.text();
  }
  const head = await fetch(`${server.url}/client.js`, { method: "HEAD" });
  assert.equal(head.status, 200);
  const after = await fetch(`${server.url}/client.js`);
  assert.equal(after.status, 200);
  await after.text();
});

test("assets imports serve the client entry in dev and build without hard-coded URLs", async (t) => {
  const root = makeProject(t, {
    "wrangler.jsonc": wranglerConfig({
      assets: { binding: "ASSETS" },
    }),
    // Stale production output: dev must never serve it for
    // the client entry, and must not need it to exist.
    "dist/browser/client.js": 'console.log("stale-production");\n',
    "src/msg.js": 'export const msg = "dev-client-v1";\n',
    "src/client.js": 'import { msg } from "./msg.js";\nconsole.log(msg);\n',
    "src/styles.css": ".box { color: red; }\n",
    "src/index.js": `
import client from "./client.js" with { type: "assets" };
import styles from "./styles.css" with { type: "assets" };

export default {
  fetch(request) {
    const url = new URL(request.url);
    if (import.meta.env.DEV) {
      if (url.pathname === "/.well-known/appspecific/com.chrome.devtools.json") {
        return Response.json({ root: "/", uuid: "dev" });
      }
    }
    const tags = [
      ...styles.styles.map(({ href }) => '<link rel="stylesheet" href="' + href + '">'),
      ...client.preloads.map(({ href }) => '<link rel="modulepreload" href="' + href + '">'),
      ...client.scripts.map(({ src }) => '<script type="module" src="' + src + '"></script>'),
    ].join("");
    return new Response("<!doctype html><head>" + tags + "</head>", {
      headers: { "content-type": "text/html" },
    });
  },
};
`,
  });
  fs.mkdirSync(path.join(root, "node_modules"), { recursive: true });
  fs.symlinkSync(
    new URL("../packages/jundle-cloudflare/node_modules/wrangler", import.meta.url).pathname,
    path.join(root, "node_modules/wrangler"),
  );
  const config = {
    root,
    clientBundle: "browser",
    bundles: {
      browser: { platform: "browser" },
      worker: {},
    },
    plugins: [cloudflare({ bundles: { worker: true } })],
    configureServer(server) {
      return () => {
        server.use(async (request) => server.runners.worker.fetch("./src/index.js", request));
      };
    },
  };
  const server = await startDev(t, root, config);

  // Dev: tags carry dev module/style URLs, never /client.js.
  const home = await (await fetch(`${server.url}/`)).text();
  assert.doesNotMatch(home, /\/client\.js"/);
  const scriptSrc = /<script type="module" src="([^"]+)">/.exec(home)?.[1];
  const styleHref = /<link rel="stylesheet" href="([^"]+)">/.exec(home)?.[1];
  assert.match(scriptSrc, /^\/@browser\/src\/client\.js\?v=\d+$/);
  assert.match(styleHref, /^\/@browser\/src\/styles\.css(\?v=\d+)?$/);
  assert.doesNotMatch(home, /modulepreload/);

  let etag;
  for (let i = 0; i < 3; i++) {
    const response = await fetch(`${server.url}${scriptSrc}`);
    assert.equal(response.status, 200);
    assert.match(response.headers.get("content-type"), /javascript/);
    const body = await response.text();
    assert.doesNotMatch(body, /stale-production|<!doctype html>/);
    etag ??= response.headers.get("etag");
  }
  assert.ok(etag, "dev entry response carries an etag");
  const revalidated = await fetch(`${server.url}${scriptSrc}`, {
    headers: { "if-none-match": etag },
  });
  assert.equal(revalidated.status, 304);
  await revalidated.text();
  assert.match(await (await fetch(`${server.url}${styleHref}`)).text(), /red/);
  assert.equal(
    (await fetch(`${server.url}/.well-known/appspecific/com.chrome.devtools.json`)).status,
    200,
  );

  // Editing the client graph serves fresh code.
  fs.writeFileSync(path.join(root, "src/client.js"), 'console.log("dev-client-v2");\n');
  const edited = await poll(async () => {
    const page = await (await fetch(`${server.url}/`)).text();
    const src = /<script type="module" src="([^"]+)">/.exec(page)?.[1];
    if (!src) return null;
    const body = await (await fetch(`${server.url}${src}`)).text();
    return body.includes("dev-client-v2") ? body : null;
  }, 10000);
  assert.ok(edited, "edited client entry is served fresh in dev");
  await server.close();

  // Production build: fingerprinted Workers Assets paths in
  // the generated config (assets directory supplied by the
  // plugin), and the DEV-only route folds out.
  await build(config);
  const outputConfig = JSON.parse(
    fs.readFileSync(path.join(root, "dist/worker/wrangler.json"), "utf8"),
  );
  assert.deepEqual(outputConfig.assets, { binding: "ASSETS", directory: "../browser" });
  assert.deepEqual(
    JSON.parse(fs.readFileSync(path.join(root, ".wrangler/deploy/config.json"), "utf8")),
    { configPath: "../../dist/worker/wrangler.json" },
  );
  const browserFiles = fs.readdirSync(path.join(root, "dist/browser"));
  const clientFile = browserFiles.find((name) => /^client-[0-9a-f]{8}\.js$/.test(name));
  const styleFile = browserFiles.find((name) => /^styles-[0-9a-f]{8}\.css$/.test(name));
  assert.ok(clientFile, `fingerprinted client chunk in ${browserFiles}`);
  assert.ok(styleFile, `fingerprinted stylesheet in ${browserFiles}`);
  assert.match(
    fs.readFileSync(path.join(root, "dist/browser", clientFile), "utf8"),
    /dev-client-v2/,
  );
  assert.match(fs.readFileSync(path.join(root, "dist/browser", styleFile), "utf8"), /red/);
  const workerFiles = fs.readdirSync(path.join(root, "dist/worker"));
  const workerCode = workerFiles
    .filter((name) => name.endsWith(".js"))
    .map((name) => fs.readFileSync(path.join(root, "dist/worker", name), "utf8"))
    .join("\n");
  assert.match(workerCode, new RegExp(clientFile.replace(".", "\\.")));
  assert.doesNotMatch(workerCode, /"uuid":"dev"/);
});

test("module fallback transform failure logs the underlying error, not just workerd's No such module", async (t) => {
  const root = makeProject(t, {
    "wrangler.jsonc": wranglerConfig(),
    "static/robots.txt": "from-public-dir",
    "src/index.js": `
import { msg } from "./msg.js";
export default { fetch() { return new Response(msg); } };
`,
    "src/msg.js": `
import { missing } from "./does-not-exist.js";
export const msg = "hello";
`,
  });
  const logged = [];
  const originalError = console.error;
  console.error = (...args) => {
    logged.push(args.join(" "));
  };
  t.after(() => {
    console.error = originalError;
  });
  const server = await startDev(t, root, basicConfig(root));
  // Miniflare cannot start while the entry fails to transform;
  // the fetch rejects with the stored creation failure.
  const outcome = await Promise.race([
    server.runners.worker.fetch("./src/index.js", new Request("http://localhost/")).then(
      () => "resolved",
      (error) => `rejected: ${error instanceof Error ? error.message : String(error)}`,
    ),
    new Promise((resolve) => setTimeout(() => resolve("timed out"), 15000)),
  ]);
  assert.notEqual(outcome, "timed out", "runner fetch hung instead of failing");
  assert.match(outcome, /^rejected:/, `runner fetch unexpectedly ${outcome}`);
  // The fallback must have logged the underlying resolution
  // error loudly instead of leaving only workerd's opaque
  // "No such module" behind.
  const failure = await poll(
    () =>
      logged.find(
        (line) =>
          line.includes("failed to transform module") &&
          line.includes("Failed to resolve") &&
          line.includes("does-not-exist.js"),
      ) ?? null,
    15000,
  );
  assert.ok(
    failure,
    `expected a loud transform failure in console output, got:\n${logged.join("\n")}`,
  );
});

test("worker throw logs a source-mapped stack in dev", async (t) => {
  const root = makeProject(t, {
    "wrangler.jsonc": wranglerConfig(),
    "src/index.js": `import { boom } from "./boom.js";\n\nexport default {\n  fetch() {\n    boom();\n    return new Response("ok");\n  },\n};\n`,
    "src/helper.js": "export function helper() {\n  return 1;\n}\n",
    // The throw is on source line 5; the served code has a
    // preamble, so the transformed line differs and only a
    // source-mapped stack points at line 5.
    "src/boom.js": `import { helper } from "./helper.js";\n\nexport function boom() {\n  helper();\n  throw new Error("oops");\n}\n`,
  });
  const config = {
    root,
    bundles: { worker: {} },
    plugins: [cloudflare({ bundles: { worker: { persistState: false } } })],
  };
  const server = await startDev(t, root, config);
  const logged = [];
  const originalError = console.error;
  console.error = (...args) => {
    logged.push(args.join(" "));
  };
  t.after(() => {
    console.error = originalError;
  });
  // A bare entry-point throw rejects with only Miniflare's
  // proxy frame; the synthetic main logs the worker's own
  // stack from inside the isolate first, and the host
  // remaps it to source positions before printing.
  await assert.rejects(
    server.runners.worker.fetch("./src/index.js", new Request("http://localhost/")),
  );
  const stack = await poll(
    () => logged.find((line) => line.includes("src/boom.js")) ?? null,
    10000,
  );
  assert.ok(stack, `expected a remapped stack in console output, got:\n${logged.join("\n")}`);
  assert.match(stack, /at boom \(src\/boom\.js:5:/);
  assert.doesNotMatch(stack, /worker%3A/);
  await server.close();
});
