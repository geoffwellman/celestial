import { availableParallelism, loadavg } from "node:os"
import { defineConfig, mergeConfig } from "vitest/config"
import viteConfig from "./vite.config.ts"

// The box is shared with other builders. Vitest runs availableParallelism() - 1 workers whatever the box is doing, so on
// a box already past its cores each worker's first render (cold: a fresh process per file) and its find waits share
// CPU with the other load and with the suite's own workers. Measured on a load-20 box: 9 workers took 99.6 s with a
// test timed out; 4 workers took 79.8 s, all 539 green. Below full load nothing changes: the default count stays.
const cores = availableParallelism()
const load = loadavg()[0]
const base = Math.max(1, cores - 1)
// never more than the default, so a small box under load gets fewer workers, never more
const maxWorkers = load > cores ? Math.min(base, Math.max(4, cores - 1 - Math.round(load - cores))) : base

export default mergeConfig(
  viteConfig,
  defineConfig({
    // the Pipelines tests draw the example in docs/pipelines.md (read ?raw, which vite checks against allow)
    server: { fs: { allow: [".", "../../../docs"] } },
    test: {
      environment: "jsdom",
      setupFiles: ["./src/test/setup.ts"],
      css: false,
      // every screen test draws the whole shell (rail, search) and types through user-event: a few
      // seconds each, which a loaded box (load 13 to 27 measured) pushes past vitest's 5 s default
      testTimeout: 20000,
      maxWorkers,
    },
  })
)
