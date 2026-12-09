import { defineConfig, mergeConfig } from "vitest/config"
import viteConfig from "./vite.config.ts"

export default mergeConfig(
  viteConfig,
  defineConfig({
    // the Pipelines tests draw the example in docs/pipelines.md (read ?raw, which vite checks against allow)
    server: { fs: { allow: [".", "../../../docs"] } },
    test: {
      environment: "jsdom",
      setupFiles: ["./src/test/setup.ts"],
      css: false,
    },
  })
)
