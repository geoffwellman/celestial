import { vi } from "vitest"

// React reports every error a boundary catches to the console. A test that breaks something on purpose expects that report and
// nothing else: those lines are dropped, and every other console error still prints. Call it in the test, and restore in afterEach.
const CAUGHT = /above error occurred|recreate this component tree|An error occurred in the/

export function quietCaught() {
  const print = console.error.bind(console)
  vi.spyOn(console, "error").mockImplementation((...args: unknown[]) => {
    if (CAUGHT.test(args.map(String).join(" "))) return
    print(...args)
  })
}
