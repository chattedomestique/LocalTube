// Lets `node --test` import the app's TypeScript helpers directly.
//
//   cd WebUI && node --import ./tests/register-ts.mjs --test "tests/*.test.mjs"
//
// Node strips the types itself (22.18+); this hook only adds the ".ts" the
// bundler-style imports in src/ leave out ("./downloadStatus"). No new
// dependency, and nothing here is part of the app bundle.
import { registerHooks } from 'node:module'

process.env.TZ = process.env.TZ ?? 'UTC'

registerHooks({
  resolve(specifier, context, nextResolve) {
    const relative = specifier.startsWith('./') || specifier.startsWith('../')
    if (relative && !/\.[a-z]+$/i.test(specifier)) {
      try {
        return nextResolve(`${specifier}.ts`, context)
      } catch {
        // fall through to the normal resolution (and its error)
      }
    }
    return nextResolve(specifier, context)
  },
})
