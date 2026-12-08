// nodeRunner plugin: explicit runners, one worker thread per
// listed bundle containing all its graphs. No runner exists for
// a bundle unless listed here.
import path from "node:path";
import { pathToFileURL } from "node:url";
import { Worker } from "node:worker_threads";

import { inlineSourceMap, type ModuleService } from "./dev.ts";
import type { EntryConfig, JundlePlugin, ModuleRunner } from "./types.ts";

export type NodeRunnerOptions = {
  bundles: string[];
};

class NodeRunner implements ModuleRunner {
  private worker: Worker;
  private nextRequestId = 1;
  private pending = new Map<
    number,
    { resolve: (value: any) => void; reject: (error: Error) => void }
  >();
  private fetchStreams = new Map<
    number,
    {
      controller: ReadableStreamDefaultController;
      resolveHead: (head: { status: number; headers: [string, string][] }) => void;
      rejectHead: (error: Error) => void;
    }
  >();

  readonly bundle: string;
  private service: ModuleService;
  constructor(bundle: string, service: ModuleService) {
    this.bundle = bundle;
    this.service = service;
    this.worker = new Worker(new URL("./node-runner-worker.js", import.meta.url), {
      workerData: { bundle, root: service.root },
      execArgv: ["--experimental-vm-modules", "--enable-source-maps", "--no-warnings"],
    });
    this.worker.on("message", (message: any) => void this.onMessage(message));
    service.onDisposeGeneration((generation, ids) => {
      this.worker.postMessage({ type: "dispose-generation", generation, ids });
    });
  }

  private async onMessage(message: any) {
    if (message.type === "fetchModule" || message.type === "resolveModule") {
      try {
        const result =
          message.type === "fetchModule"
            ? await this.fetchModule(message.id, message.generation)
            : await this.resolveModule(message.specifier, message.referrer, message.generation);
        this.worker.postMessage({
          type: "rpc-result",
          requestId: message.requestId,
          result,
        });
      } catch (error) {
        this.worker.postMessage({
          type: "rpc-result",
          requestId: message.requestId,
          error: error instanceof Error ? error.message : String(error),
        });
      }
      return;
    }
    if (message.type === "fetch-response") {
      this.fetchStreams.get(message.requestId)?.resolveHead({
        status: message.status,
        headers: message.headers,
      });
      return;
    }
    if (message.type === "fetch-response-chunk") {
      this.fetchStreams.get(message.requestId)?.controller.enqueue(message.chunk);
      return;
    }
    if (message.type === "fetch-response-end") {
      try {
        this.fetchStreams.get(message.requestId)?.controller.close();
      } catch {
        // already closed
      }
      this.fetchStreams.delete(message.requestId);
      return;
    }
    if (message.type === "fetch-response-error") {
      const stream = this.fetchStreams.get(message.requestId);
      stream?.rejectHead(new Error(message.error));
      try {
        stream?.controller.error(new Error(message.error));
      } catch {
        // head already resolved
      }
      this.fetchStreams.delete(message.requestId);
      return;
    }
    const entry = this.pending.get(message.requestId);
    if (!entry) return;
    this.pending.delete(message.requestId);
    if (message.error) entry.reject(new Error(message.error));
    else entry.resolve(message);
  }

  private async fetchModule(id: string, generation: number) {
    if (id === "jundle:empty") {
      return { external: false, code: "export {};\n", version: 1, generation };
    }
    const mod = this.service.module(id, generation);
    if (!mod || mod.kind === "external") {
      return {
        external: true,
        specifier: id.startsWith("external:") ? id.slice("external:".length) : id,
      };
    }
    const code = await this.service.moduleCode(id, generation);
    const finalized = this.service.finalize(code, "runner", generation);
    return {
      external: false,
      code: inlineSourceMap(finalized, code.map, 0),
      version: this.service.version(id),
      generation,
      fileUrl:
        mod.file.includes(":") || mod.file.startsWith("\0")
          ? undefined
          : pathToFileURL(path.resolve(this.service.root, mod.file)).href,
    };
  }

  private async resolveModule(specifier: string, referrer: string, generation: number) {
    if (specifier === "jundle:empty") {
      return { id: specifier, version: 1, generation };
    }
    const referrerModule = this.service.module(referrer, generation);
    if (this.service.module(specifier, generation)) {
      return {
        id: specifier,
        version: this.service.version(specifier),
        generation,
      };
    }
    const bundle = referrerModule?.bundle ?? this.bundle;
    const resolved = await this.service.resolve(
      bundle,
      referrerModule?.environment ?? undefined,
      specifier,
      referrer,
      generation,
    );
    return {
      id: resolved.id,
      version: resolved.external ? 1 : this.service.version(resolved.id),
      generation,
    };
  }

  private call(message: Record<string, unknown>): Promise<any> {
    const requestId = this.nextRequestId++;
    return new Promise((resolve, reject) => {
      this.pending.set(requestId, { resolve, reject });
      this.worker.postMessage({ ...message, requestId });
    });
  }

  async fetch(entry: string | EntryConfig, request: Request): Promise<Response> {
    const pin = this.service.pinGeneration();
    try {
      const canonical = await this.service.entryId(
        this.bundle,
        undefined,
        entry,
        pin.generation,
      );
      const response = await this.fetchExport(canonical, pin.generation, request);
      if (!response.body) {
        pin.release();
        return response;
      }
      const reader = response.body.getReader();
      const body = new ReadableStream({
        async pull(controller) {
          try {
            const { done, value } = await reader.read();
            if (done) {
              controller.close();
              pin.release();
            } else {
              controller.enqueue(value);
            }
          } catch (error) {
            controller.error(error);
            pin.release();
          }
        },
        cancel(reason) {
          pin.release();
          return reader.cancel(reason);
        },
      });
      return new Response(body, {
        status: response.status,
        statusText: response.statusText,
        headers: response.headers,
      });
    } catch (error) {
      pin.release();
      throw error;
    }
  }

  private async fetchExport(
    id: string,
    generation: number,
    request: Request,
  ): Promise<Response> {
    const requestId = this.nextRequestId++;
    let streamController: ReadableStreamDefaultController | null = null;
    const body = new ReadableStream({
      start(controller) {
        streamController = controller;
      },
    });
    const head = new Promise<{ status: number; headers: [string, string][] }>(
      (resolveHead, rejectHead) => {
        this.fetchStreams.set(requestId, {
          controller: streamController as unknown as ReadableStreamDefaultController,
          resolveHead,
          rejectHead,
        });
      },
    );
    const hasBody = request.method !== "GET" && request.method !== "HEAD" && !!request.body;
    this.worker.postMessage({
      type: "fetch",
      requestId,
      id,
      version: this.service.version(id),
      generation,
      method_: request.method,
      url: request.url,
      headers: [...request.headers.entries()],
      hasBody,
    });
    if (hasBody) {
      const reader = request.body!.getReader();
      void (async () => {
        try {
          for (;;) {
            const { done, value } = await reader.read();
            if (done) break;
            this.worker.postMessage({ type: "fetch-chunk", requestId, chunk: value });
          }
          this.worker.postMessage({ type: "fetch-end", requestId });
        } catch {
          this.worker.postMessage({ type: "fetch-abort", requestId });
        }
      })();
    }
    request.signal.addEventListener("abort", () => {
      this.worker.postMessage({ type: "fetch-abort", requestId });
    });
    const { status, headers } = await head;
    return new Response(body, { status, headers });
  }

  async close() {
    await this.worker.terminate();
  }
}

export function nodeRunner(options: NodeRunnerOptions): JundlePlugin {
  return {
    name: "jundle:node-runner",
    createRunners(service) {
      const runners: Record<string, ModuleRunner> = {};
      for (const bundle of options.bundles) {
        runners[bundle] = new NodeRunner(bundle, service as ModuleService);
      }
      return runners;
    },
  };
}

export default nodeRunner;
