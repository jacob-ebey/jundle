export default {
  fetch(request: Request): Response {
    const url = new URL(request.url);
    if (import.meta.env.DEV) {
      if (url.pathname === "/.well-known/appspecific/com.chrome.devtools.json") {
        return Response.json({
          root: typeof process !== "undefined" && process.cwd ? process.cwd() : "/",
          uuid: crypto.randomUUID(),
        });
      }
    }
    if (url.pathname === "/api/hello") {
      return Response.json({ hello: "from the worker" });
    }
    return new Response(
      '<!doctype html><div id="app"></div><script type="module" src="/client.js"></script>',
      { headers: { "content-type": "text/html" } },
    );
  },
};
