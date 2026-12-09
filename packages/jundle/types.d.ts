declare module "*" with { type: "text" } {
  const text: string;
  export default text;
}

declare module "*" with { type: "url" } {
  const url: string;
  export default url;
}

// Cross-bundle entry assets: the target becomes a root in
// the named bundle (bundle attribute, default clientBundle).
// Data only; render the tags yourself.
declare module "*" with { type: "assets" } {
  const assets: {
    scripts: { src: string }[];
    preloads: { href: string }[];
    styles: { href: string }[];
  };
  export default assets;
}

declare module "*.css" {}

interface ImportGlobOptions {
  eager?: boolean;
  import?: string;
  query?: string | Record<string, string | number | boolean>;
  as?: string;
  base?: string;
  exhaustive?: boolean;
  caseSensitive?: boolean;
  /** Per-import environment, same as the `env` import attribute. */
  env?: string;
}

interface ImportMetaEnv {
  readonly MODE: "development" | "production";
  readonly DEV: boolean;
  readonly PROD: boolean;
  /**
   * Resolution context(s) of the graph this module is built
   * for: a string for one context, an array for several,
   * undefined for none.
   */
  readonly CONTEXT: string | string[] | undefined;
  /** Name of the bundle this module is built for. */
  readonly BUNDLE: string;
  [key: string]: unknown;
}

interface ImportMetaHot {
  readonly data: Record<string, unknown>;
  accept(callback?: (mod: unknown) => void): void;
  accept(deps: string | string[], callback: (mod: unknown) => void): void;
  dispose(callback: (data: Record<string, unknown>) => void): void;
  prune(callback: (data: Record<string, unknown>) => void): void;
  decline(): void;
  invalidate(): void;
  on(event: string, callback: (data: unknown) => unknown): void;
  send(event: string, data?: unknown): void;
}

interface ImportMeta {
  readonly env: ImportMetaEnv;
  readonly hot?: ImportMetaHot;
  glob<T = unknown>(
    pattern: string | string[],
    options: ImportGlobOptions & { eager: true },
  ): Record<string, T>;
  glob<T = unknown>(
    pattern: string | string[],
    options?: ImportGlobOptions & { eager?: false },
  ): Record<string, () => Promise<T>>;
}
