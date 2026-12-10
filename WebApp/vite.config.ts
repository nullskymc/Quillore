import { defineConfig } from "vite"
import { quilloreDevPlugin } from "./dev/vault-dev"

// Relative base so dist/index.html loads from a file URL inside WKWebView
// (quillore:// or a folder reference) as well as from the dev server.
export default defineConfig(({ command }) => ({
  base: "./",
  esbuild: { jsx: "automatic", jsxImportSource: "preact" },
  define: {
    __QUILLORE_DEV_PDF__: JSON.stringify(command === "serve" && Boolean(process.env.QUILLORE_DEV_VAULT)),
  },
  // Dev server also serves /__quillore/search for lexical checks.
  plugins: command === "serve" ? [quilloreDevPlugin()] : [],
  server: {
    host: "127.0.0.1",
    port: 5174,
    strictPort: true,
  },
  preview: {
    host: "127.0.0.1",
    port: 5174,
    strictPort: true,
  },
  build: {
    outDir: "dist",
    emptyOutDir: true,
    target: "safari18",
    cssCodeSplit: false,
    modulePreload: { polyfill: false },
    assetsInlineLimit: 0,
  },
}))
