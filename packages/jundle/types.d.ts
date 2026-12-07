declare module "*" with { type: "text" } {
  const text: string;
  export default text;
}

declare module "*" with { type: "url", bundle: string } {
  const url: string;
  export default url;
}

declare module "*.css" { }
