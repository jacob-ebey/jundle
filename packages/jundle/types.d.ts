declare module "*" with { type: "text" } {
  const text: string;
  export default text;
}

declare module "*" with { type: "json" } {
  const data: unknown;
  export default data;
}

declare module "*" with { type: "url" } {
  const url: string;
  export default url;
}

declare module "*" with { type: "url", bundle: string } {
  const url: string;
  export default url;
}

declare module "*.css" {}

declare module "*.module.css" {
  const classes: Record<string, string>;
  export = classes;
}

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
  [key: string]: unknown;
}

interface ImportMeta {
  readonly env: ImportMetaEnv;
  glob<T = unknown>(
    pattern: string | string[],
    options: ImportGlobOptions & { eager: true },
  ): Record<string, T>;
  glob<T = unknown>(
    pattern: string | string[],
    options?: ImportGlobOptions & { eager?: false },
  ): Record<string, () => Promise<T>>;
}
