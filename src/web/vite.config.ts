import { defineConfig, type Plugin } from "vite"
import { quilloreDevPlugin } from "./dev/vault-dev"
import { pruneRadixComponentsCss } from "./radix-css-prune"

// Prune unused @radix-ui/themes component CSS rules at build and dev time so
// only the Radix components imported by Quillore ship in the eager stylesheet.
function radixComponentsCssPrune(): Plugin {
  return {
    name: "radix-components-css-prune",
    enforce: "pre",
    transform(code, id) {
      const cleanId = id.split("?")[0]!.replace(/\\/g, "/")
      if (!cleanId.endsWith("/@radix-ui/themes/components.css")) return null
      return {
        code: pruneRadixComponentsCss(code, { stripBreakpoints: true }),
        map: null,
      }
    },
  }
}

// KaTeX ships woff2, woff, and ttf for the same faces. Safari 18 takes woff2.
// Match `.woff)` exactly so `.woff2)` stays.
function katexWoff2Only(): Plugin {
  return {
    name: "katex-woff2-only",
    enforce: "post",
    generateBundle(_options, bundle) {
      for (const file of Object.values(bundle)) {
        if (file.type !== "asset" || file.source == null) continue
        const text = typeof file.source === "string" ? file.source : new TextDecoder().decode(file.source)
        if (!text.includes("KaTeX_Main")) continue
        file.source = text
          .replace(/,url\([^)]+\.woff\) format\("[^"]+"\)/g, "")
          .replace(/,url\([^)]+\.ttf\) format\("[^"]+"\)/g, "")
          .replace(/body\{counter-reset:[^}]+\}/g, "")
      }
      for (const name of Object.keys(bundle)) {
        if (/KaTeX_.*\.(?:woff|ttf)$/.test(name)) delete bundle[name]
      }
    },
  }
}

// Relative base so dist/index.html loads from a file URL inside WKWebView
// (quillore:// or a folder reference) as well as from the dev server.
export default defineConfig(({ command }) => ({
  base: "./",
  resolve: {
    alias: {
      react: "preact/compat",
      "react-dom/test-utils": "preact/test-utils",
      "react-dom": "preact/compat",
      "react/jsx-runtime": "preact/jsx-runtime",
    },
  },
  esbuild: { jsx: "automatic", jsxImportSource: "preact" },
  define: {
    __QUILLORE_DEV_PDF__: JSON.stringify(command === "serve" && Boolean(process.env.QUILLORE_DEV_VAULT)),
  },
  // Dev server also serves /__quillore/search for lexical checks.
  plugins: [radixComponentsCssPrune(), katexWoff2Only(), ...(command === "serve" ? [quilloreDevPlugin()] : [])],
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
    cssCodeSplit: true,
    modulePreload: { polyfill: false },
    assetsInlineLimit: 0,
  },
}))
