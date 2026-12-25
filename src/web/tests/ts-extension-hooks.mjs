import { readFile } from "node:fs/promises"
import { fileURLToPath } from "node:url"
import ts from "typescript"

// Lets node --test load app sources that use bundler-style extensionless imports, TSX, and CSS imports.
export async function resolve(specifier, context, next) {
  if (specifier === "react" || specifier === "react-dom") {
    return next("preact/compat", context)
  }
  if (specifier === "react/jsx-runtime") {
    return next("preact/jsx-runtime", context)
  }
  if (specifier.endsWith(".css")) {
    return { url: "data:text/javascript,export%20default%20%7B%7D", shortCircuit: true }
  }
  if (specifier.endsWith("?url")) {
    return { url: "data:text/javascript,export%20default%20%22%22", shortCircuit: true }
  }
  try {
    return await next(specifier, context)
  } catch (error) {
    const relative = specifier.startsWith("./") || specifier.startsWith("../")
    if (relative && !/\.(?:ts|tsx|js|jsx|mjs|cjs|json|css)$/i.test(specifier)) {
      try {
        return await next(specifier + ".ts", context)
      } catch {
        return await next(specifier + ".tsx", context)
      }
    }
    throw error
  }
}

export async function load(url, context, next) {
  if (url.endsWith(".tsx") || (url.endsWith(".ts") && !url.includes("/node_modules/"))) {
    const source = await readFile(fileURLToPath(url), "utf8")
    const transpiled = ts.transpileModule(source, {
      fileName: fileURLToPath(url),
      compilerOptions: {
        module: ts.ModuleKind.ESNext,
        target: ts.ScriptTarget.ES2022,
        jsx: ts.JsxEmit.ReactJSX,
        jsxImportSource: "preact",
      },
    })
    return {
      format: "module",
      shortCircuit: true,
      source: transpiled.outputText,
    }
  }
  return next(url, context)
}
