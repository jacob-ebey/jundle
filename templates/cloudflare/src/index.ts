export default {
  fetch(request: Request): Response {
    const url = new URL(request.url);
    if (url.pathname === "/api/hello") {
      return Response.json({ hello: "from the worker" });
    }
    return new Response(
      '<!doctype html><div id="app"></div><script type="module" src="/client.js"></script>',
      { headers: { "content-type": "text/html" } },
    );
  },
};
