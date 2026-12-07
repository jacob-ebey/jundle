import { spawn } from "node:child_process";
import * as fs from "node:fs";
import * as http from "node:http";
import * as path from "node:path";
import { gzipSync } from "node:zlib";

// The Sonda report app (MIT, https://sonda.dev), bundled into
// jundle at build time via a text import — sonda is a
// devDependency only, never a production dependency.
import template from "../node_modules/sonda/dist/index.html" with { type: "text" };

export type AnalyzeOptions = {
  port?: number;
  host?: string;
  open?: boolean;
};

/** Serve the Sonda application against a report JSON file. */
export async function analyze(
  reportPath: string,
  options: AnalyzeOptions = {},
): Promise<http.Server> {
  const resolved = path.resolve(reportPath);
  // Validate up front so a bad path fails before serving.
  JSON.parse(fs.readFileSync(resolved, "utf8"));

  const server = http.createServer((req, res) => {
    if (req.url !== "/" && req.url !== "/index.html") {
      res.writeHead(404).end();
      return;
    }
    try {
      // Re-read per request so rebuilding the report and
      // refreshing the page picks up the new data.
      const report = fs.readFileSync(resolved, "utf8");
      JSON.parse(report);
      const data = gzipSync(report).toString("base64");
      res
        .writeHead(200, { "content-type": "text/html; charset=utf-8" })
        .end(template.replace("__REPORT_DATA__", data));
    } catch (error) {
      res
        .writeHead(500, { "content-type": "text/plain" })
        .end(`Failed to read report: ${(error as Error).message}`);
    }
  });

  const host = options.host ?? "127.0.0.1";
  await new Promise<void>((resolve) => server.listen(options.port ?? 0, host, resolve));
  const address = server.address();
  const port = typeof address === "object" && address ? address.port : options.port;
  const url = `http://${host}:${port}/`;
  console.log(`Sonda report: ${url}`);
  if (options.open !== false) openBrowser(url);
  return server;
}

function openBrowser(url: string): void {
  const command =
    process.platform === "darwin" ? "open" : process.platform === "win32" ? "start" : "xdg-open";
  spawn(command, [url], { detached: true, stdio: "ignore", shell: process.platform === "win32" })
    .on("error", () => {})
    .unref();
}
