import { tailwindcss } from "@jundle/tailwindcss";
import { defineConfig } from "jundle";
import { cjsToEsm } from "jundle/plugins/cjs-to-esm";
import { nodeRunner } from "jundle/plugins/node-runner";
import { react } from "jundle/plugins/react";

const externals = ["@hono/node-server", "hono", "remix", "..."];

export default defineConfig({
  clientBundle: "browser",
  serverBundle: "node",
  bundles: {
    browser: {
      graph: {
        resolution: {
          context: "react-client",
        },
      },
    },
    node: {
      entries: ["./src/router-hono.tsx", "./src/router-remix.tsx"],
      graph: {
        resolution: {
          conditions: ["react-server", "..."],
          context: "react-server",
          externals,
        },
        environments: {
          "react-client": {
            context: "react-client",
            externals,
          },
        },
      },
    },
  },
  plugins: [cjsToEsm(), react(), tailwindcss(), nodeRunner({ bundles: ["node"] })],
  configureServer(server) {
    return () => {
      server.use(async (request) => {
        const url = new URL(request.url);
        if (url.pathname === "/.well-known/appspecific/com.chrome.devtools.json") {
          return Response.json({
            root: process.cwd(),
            uuid: crypto.randomUUID(),
          });
        }

        return server.runners.node.fetch("./src/router-hono.tsx", request);
      });
    };
  },
});
