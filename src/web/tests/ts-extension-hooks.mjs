import fs from "node:fs/promises"
import { fileURLToPath } from "node:url"
import ts from "typescript"

// Lets node --test load app sources that use bundler-style extensionless imports and Preact TSX.
export async function resolve(specifier, context, next) {
  try {
    return await next(specifier, context)
  } catch (error) {
    const relative = specifier.startsWith("./") || specifier.startsWith("../")
    if (relative && !/\.[a-z]+$/i.test(specifier)) {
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
  if (url.endsWith(".tsx")) {
    const source = await fs.readFile(fileURLToPath(url), "utf8")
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

