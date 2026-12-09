import { Hono } from "hono";
import { csrf } from "hono/csrf";

import { render } from "./render.tsx";

const app = new Hono().use(csrf());

app.get("*", (c) => render(new URL(c.req.url).pathname));

export default app;
