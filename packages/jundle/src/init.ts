import { spawnSync } from "node:child_process";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import * as readline from "node:readline";

// Internal overrides for tests; not part of the public CLI surface.
const REPO_URL = process.env.JUNDLE_INIT_REPO ?? "https://github.com/jacob-ebey/jundle.git";
const REGISTRY_URL = (process.env.JUNDLE_INIT_REGISTRY ?? "https://registry.npmjs.org").replace(
  /\/$/,
  "",
);

const DEPENDENCY_SECTIONS = [
  "dependencies",
  "devDependencies",
  "peerDependencies",
  "optionalDependencies",
] as const;

// Build artifacts that may exist in a template directory but must never
// be copied into a fresh project.
const EXCLUDED_NAMES = new Set(["node_modules", "dist", ".wrangler", ".git", "zig-out"]);

export type InitOptions = {
  template?: string;
  dir?: string;
};

export async function init(options: InitOptions): Promise<void> {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "jundle-init-"));
  try {
    const repoDir = path.join(tmp, "repo");
    clone(repoDir);
    const templates = listTemplates(repoDir);
    if (templates.length === 0) {
      throw new Error(`No templates found in ${REPO_URL} (expected templates/*/package.json).`);
    }

    const rl = readline.createInterface({ input: process.stdin, output: process.stdout });
    const ask = makeAsk(rl);
    try {
      const template = options.template ?? (await promptTemplate(ask, templates));
      if (!templates.includes(template)) {
        throw new Error(
          `Unknown template ${JSON.stringify(template)}. Available templates: ${templates.join(", ")}.`,
        );
      }
      const dir = options.dir ?? (await promptDir(ask));
      if (dir.trim() === "") {
        throw new Error("Directory must not be empty.");
      }
      const target = path.resolve(dir);
      assertTargetAvailable(target);

      // Resolve registry versions before touching the target, so a
      // registry failure leaves no half-scaffold blocking a retry.
      const templateDir = path.join(repoDir, "templates", template);
      const packageJson = await rewrittenPackageJson(templateDir, target);

      fs.mkdirSync(target, { recursive: true });
      fs.cpSync(templateDir, target, {
        recursive: true,
        filter: (source) => !EXCLUDED_NAMES.has(path.basename(source)),
      });
      fs.writeFileSync(path.join(target, "package.json"), packageJson);

      console.log(`\nCreated ${template} template in ${target}`);
      console.log("\nNext steps:");
      if (target !== process.cwd()) {
        console.log(`  cd ${path.relative(process.cwd(), target) || target}`);
      }
      console.log("  npm install");
      console.log("  npm run dev");
    } finally {
      rl.close();
    }
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
}

function clone(repoDir: string): void {
  const result = spawnSync("git", ["clone", "--depth", "1", "--", REPO_URL, repoDir], {
    encoding: "utf8",
  });
  if (result.error !== undefined) {
    throw new Error(`Failed to run git clone (is git installed?): ${result.error.message}`);
  }
  if (result.status !== 0) {
    const detail = result.stderr.trim();
    throw new Error(`Failed to clone ${REPO_URL}${detail === "" ? "" : `:\n${detail}`}`);
  }
}

function listTemplates(repoDir: string): string[] {
  const templatesDir = path.join(repoDir, "templates");
  if (!fs.existsSync(templatesDir)) return [];
  return fs
    .readdirSync(templatesDir, { withFileTypes: true })
    .filter(
      (entry) =>
        entry.isDirectory() && fs.existsSync(path.join(templatesDir, entry.name, "package.json")),
    )
    .map((entry) => entry.name)
    .sort();
}

// Line-queue prompter: buffered lines survive between questions (piped
// input), and EOF fails loudly instead of hanging or silently accepting
// a default in non-interactive use.
function makeAsk(rl: readline.Interface): (question: string) => Promise<string> {
  const lines: string[] = [];
  const waiters: ((line: string | null) => void)[] = [];
  let closed = false;
  rl.on("line", (line) => {
    const waiter = waiters.shift();
    if (waiter !== undefined) waiter(line);
    else lines.push(line);
  });
  rl.on("close", () => {
    closed = true;
    for (const waiter of waiters.splice(0)) waiter(null);
  });
  return async (question) => {
    process.stdout.write(question);
    const line =
      lines.shift() ??
      (closed ? null : await new Promise<string | null>((resolve) => waiters.push(resolve)));
    if (line === null) {
      throw new Error(
        "No input available. Pass --template and --dir to run jundle init non-interactively.",
      );
    }
    return line;
  };
}

async function promptTemplate(
  ask: (question: string) => Promise<string>,
  templates: string[],
): Promise<string> {
  console.log("Available templates:");
  templates.forEach((template, index) => {
    console.log(`  ${index + 1}. ${template}`);
  });
  for (;;) {
    const answer = (await ask("Template (number or name): ")).trim();
    if (templates.includes(answer)) return answer;
    const index = Number(answer);
    if (Number.isInteger(index) && index >= 1 && index <= templates.length) {
      return templates[index - 1];
    }
    console.log(
      `Invalid selection ${JSON.stringify(answer)}. Enter a number 1-${templates.length} or a template name.`,
    );
  }
}

async function promptDir(ask: (question: string) => Promise<string>): Promise<string> {
  const answer = (await ask("Directory (my-jundle-app): ")).trim();
  return answer === "" ? "my-jundle-app" : answer;
}

function assertTargetAvailable(target: string): void {
  if (!fs.existsSync(target)) return;
  if (!fs.statSync(target).isDirectory()) {
    throw new Error(`${target} already exists and is not a directory.`);
  }
  if (fs.readdirSync(target).length > 0) {
    throw new Error(`${target} already exists and is not empty. Refusing to overwrite it.`);
  }
}

async function rewrittenPackageJson(templateDir: string, target: string): Promise<string> {
  const packageJson = JSON.parse(
    fs.readFileSync(path.join(templateDir, "package.json"), "utf8"),
  ) as Record<string, unknown>;
  packageJson.name = sanitizePackageName(path.basename(target));

  const rewrites: { section: string; name: string }[] = [];
  for (const section of DEPENDENCY_SECTIONS) {
    const dependencies = packageJson[section];
    if (typeof dependencies !== "object" || dependencies === null) continue;
    for (const [name, range] of Object.entries(dependencies as Record<string, unknown>)) {
      if (
        typeof range === "string" &&
        (range.startsWith("workspace:") || range.startsWith("catalog:"))
      ) {
        rewrites.push({ section, name });
      }
    }
  }

  const versions = new Map<string, string>();
  await Promise.all(
    [...new Set(rewrites.map((rewrite) => rewrite.name))].map(async (name) => {
      versions.set(name, await latestVersion(name));
    }),
  );
  for (const { section, name } of rewrites) {
    (packageJson[section] as Record<string, string>)[name] = `${versions.get(name)}`;
  }

  return JSON.stringify(packageJson, null, 2) + "\n";
}

async function latestVersion(name: string): Promise<string> {
  const url = `${REGISTRY_URL}/${encodeURIComponent(name)}/latest`;
  let response: Response;
  try {
    response = await fetch(url);
  } catch (error) {
    throw new Error(
      `Failed to fetch latest version of ${name} from ${url}: ${(error as Error).message}`,
    );
  }
  if (!response.ok) {
    throw new Error(
      `Failed to fetch latest version of ${name} from ${url}: HTTP ${response.status}.`,
    );
  }
  const body = (await response.json()) as { version?: unknown };
  if (typeof body.version !== "string" || body.version === "") {
    throw new Error(`npm registry response for ${name} did not include a version.`);
  }
  return body.version;
}

function sanitizePackageName(name: string): string {
  const sanitized = name
    .toLowerCase()
    .replace(/[^a-z0-9-._~]+/g, "-")
    .replace(/^[._-]+/, "")
    .replace(/-+$/, "");
  return sanitized === "" ? "my-jundle-app" : sanitized;
}
