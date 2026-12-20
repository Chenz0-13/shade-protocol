import { createReadStream } from "node:fs";
import { defineConfig, type Plugin } from "vite";
import { fileURLToPath, URL } from "node:url";

function shaderAgentWidget(): Plugin {
  const widgetPath = fileURLToPath(new URL("../website/shader-agent-widget.js", import.meta.url));
  return {
    name: "shader-agent-widget",
    configureServer(server) {
      server.middlewares.use((req, res, next) => {
        const path = req.url?.split("?")[0];
        if (path !== "/shader-agent-widget.js") {
          next();
          return;
        }
        res.setHeader("content-type", "text/javascript; charset=utf-8");
        createReadStream(widgetPath).pipe(res);
      });
    },
  };
}

export default defineConfig({
  root: fileURLToPath(new URL(".", import.meta.url)),
  base: "./",
  plugins: [shaderAgentWidget()],
  server: {
    fs: {
      allow: [fileURLToPath(new URL("..", import.meta.url))],
    },
  },
  build: {
    outDir: fileURLToPath(new URL("../website/app", import.meta.url)),
    emptyOutDir: true,
    sourcemap: false,
    chunkSizeWarningLimit: 2500,
  },
  resolve: {
    alias: {
      buffer: "buffer",
    },
  },
});
