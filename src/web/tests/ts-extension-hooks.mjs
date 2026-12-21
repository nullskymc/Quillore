// Lets node --test load app sources that use bundler-style extensionless imports.
export async function resolve(specifier, context, next) {
  try {
    return await next(specifier, context)
  } catch (error) {
    const relative = specifier.startsWith("./") || specifier.startsWith("../")
    if (relative && !/\.[a-z]+$/i.test(specifier)) return next(specifier + ".ts", context)
    throw error
  }
}
