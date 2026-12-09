// Behavior tests for `jundle init`: template selection by flag and by
// prompt, directory handling, and workspace:/catalog: rewriting against
// the npm registry. A local git repo and a local registry server stand
// in for GitHub and npm via the internal env overrides.
import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

const cli = fileURLToPath(new URL("../packages/jundle/cli.js", import.meta.url));

const VERSIONS = {
  jundle: "1.2.3",
  "@jundle/vue": "1.2.3",
  vue: "3.5.0",
  hono: "4.0.0",
};

async function setup(t) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "jundle-init-test-"));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));

  const repo = path.join(root, "repo");
  const write = (file, contents) => {
    const dest = path.join(repo, file);
    fs.mkdirSync(path.dirname(dest), { recursive: true });
    fs.writeFileSync(dest, contents);
  };
  write(
    "templates/alpha/package.json",
    JSON.stringify({
      name: "template-alpha",
      private: true,
      type: "module",
      scripts: { dev: "jundle dev" },
      dependencies: { hono: "catalog:", untouched: "^9.9.9" },
      devDependencies: {
        jundle: "workspace:*",
        "@jundle/vue": "workspace:*",
        vue: "catalog:",
      },
    }),
  );
  write("templates/alpha/src/index.ts", "export {};\n");
  write("templates/alpha/node_modules/junk/index.js", "junk");
  write("templates/alpha/dist/junk.js", "junk");
  write(
    "templates/beta/package.json",
    JSON.stringify({ name: "template-beta", private: true, type: "module" }),
  );
  write("templates/beta/README.md", "beta\n");
  // No package.json: not a template, must not be listed.
  write("templates/node/placeholder.txt", "not a template\n");
  execFileSync("git", ["init", "-q", repo]);
  execFileSync("git", ["-C", repo, "add", "-A"]);
  execFileSync("git", [
    "-C",
    repo,
    "-c",
    "user.email=test@example.com",
    "-c",
    "user.name=Test",
    "commit",
    "-qm",
    "templates",
  ]);

  const registry = http.createServer((req, res) => {
    const match = /^\/(.+)\/latest$/.exec(req.url ?? "");
    const name = match === null ? null : decodeURIComponent(match[1]);
    if (name === null || !(name in VERSIONS)) {
      res.writeHead(404, { "content-type": "application/json" });
      res.end(JSON.stringify({ error: "not found" }));
      return;
    }
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({ name, version: VERSIONS[name] }));
  });
  await new Promise((resolve) => registry.listen(0, "127.0.0.1", resolve));
  t.after(() => registry.close());

  const cwd = path.join(root, "cwd");
  fs.mkdirSync(cwd);
  const env = {
    ...process.env,
    JUNDLE_INIT_REPO: repo,
    JUNDLE_INIT_REGISTRY: `http://127.0.0.1:${registry.address().port}`,
  };
  return { root, cwd, env };
}

function runInit(env, cwd, args, input = "") {
  return new Promise((resolve, reject) => {
    const child = spawn(process.execPath, [cli, "init", ...args], { cwd, env });
    let stdout = "";
    let stderr = "";
    child.stdout.on("data", (chunk) => (stdout += chunk));
    child.stderr.on("data", (chunk) => (stderr += chunk));
    child.on("error", reject);
    child.on("close", (status) => resolve({ status, stdout, stderr }));
    child.stdin.end(input);
  });
}

test("init with flags copies template and rewrites workspace/catalog refs", async (t) => {
  const { cwd, env } = await setup(t);
  const result = await runInit(env, cwd, ["--template", "alpha", "--dir", "my-app"]);
  assert.equal(result.status, 0, result.stderr);

  const target = path.join(cwd, "my-app");
  assert.equal(fs.readFileSync(path.join(target, "src/index.ts"), "utf8"), "export {};\n");
  assert.equal(fs.existsSync(path.join(target, "node_modules")), false);
  assert.equal(fs.existsSync(path.join(target, "dist")), false);

  const packageJson = JSON.parse(fs.readFileSync(path.join(target, "package.json"), "utf8"));
  assert.equal(packageJson.name, "my-app");
  assert.equal(packageJson.dependencies.hono, "4.0.0");
  assert.equal(packageJson.dependencies.untouched, "^9.9.9");
  assert.equal(packageJson.devDependencies.jundle, "1.2.3");
  assert.equal(packageJson.devDependencies["@jundle/vue"], "1.2.3");
  assert.equal(packageJson.devDependencies.vue, "3.5.0");
  assert.match(result.stdout, /npm install/);
});

test("init prompts for template and directory", async (t) => {
  const { cwd, env } = await setup(t);
  // Template #2 (beta), then empty directory answer for the default.
  const result = await runInit(env, cwd, [], "2\n\n");
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, /1\. alpha/);
  assert.match(result.stdout, /2\. beta/);
  assert.doesNotMatch(result.stdout, /node/);
  const packageJson = JSON.parse(
    fs.readFileSync(path.join(cwd, "my-jundle-app/package.json"), "utf8"),
  );
  assert.equal(packageJson.name, "my-jundle-app");
});

test("init rejects an unknown template listing available ones", async (t) => {
  const { cwd, env } = await setup(t);
  const result = await runInit(env, cwd, ["--template", "nope", "--dir", "app"]);
  assert.equal(result.status, 1);
  assert.match(result.stderr, /Unknown template "nope".*alpha, beta/);
  assert.equal(fs.existsSync(path.join(cwd, "app")), false);
});

test("init refuses a non-empty target directory", async (t) => {
  const { cwd, env } = await setup(t);
  fs.mkdirSync(path.join(cwd, "app"));
  fs.writeFileSync(path.join(cwd, "app/existing.txt"), "keep me");
  const result = await runInit(env, cwd, ["--template", "beta", "--dir", "app"]);
  assert.equal(result.status, 1);
  assert.match(result.stderr, /not empty/);
  assert.equal(fs.readFileSync(path.join(cwd, "app/existing.txt"), "utf8"), "keep me");
});

test("init allows an empty existing directory", async (t) => {
  const { cwd, env } = await setup(t);
  fs.mkdirSync(path.join(cwd, "app"));
  const result = await runInit(env, cwd, ["--template", "beta", "--dir", "app"]);
  assert.equal(result.status, 0, result.stderr);
  assert.equal(fs.existsSync(path.join(cwd, "app/README.md")), true);
});

test("init without flags or input fails loudly", async (t) => {
  const { cwd, env } = await setup(t);
  const result = await runInit(env, cwd, [], "");
  assert.equal(result.status, 1);
  assert.match(result.stderr, /--template and --dir/);
});

test("init fails loudly when a package is missing from the registry", async (t) => {
  const { cwd, env } = await setup(t);
  const result = await runInit({ ...env, JUNDLE_INIT_REGISTRY: "http://127.0.0.1:1" }, cwd, [
    "--template",
    "alpha",
    "--dir",
    "app",
  ]);
  assert.equal(result.status, 1);
  assert.match(result.stderr, /Failed to fetch latest version of/);
  // No half-scaffold: the target must not exist, so a retry can proceed.
  assert.equal(fs.existsSync(path.join(cwd, "app")), false);
});

test("init registry failure leaves a pre-existing empty directory empty", async (t) => {
  const { cwd, env } = await setup(t);
  fs.mkdirSync(path.join(cwd, "app"));
  const result = await runInit({ ...env, JUNDLE_INIT_REGISTRY: "http://127.0.0.1:1" }, cwd, [
    "--template",
    "alpha",
    "--dir",
    "app",
  ]);
  assert.equal(result.status, 1);
  assert.match(result.stderr, /Failed to fetch latest version of/);
  assert.deepEqual(fs.readdirSync(path.join(cwd, "app")), []);
});
