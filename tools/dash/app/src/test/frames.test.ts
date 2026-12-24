import { expect, test, vi } from "vitest"

// The agent waits for animation frames, so a page whose frames have stopped hangs its test until the time limit.
test("a test that ends with fake timers in the middle of a frame does not stop the frames of the tests after it", async () => {
  vi.useFakeTimers()
  const button = document.body.appendChild(document.createElement("button"))
  button.focus()
  // jsdom moves the focus on the next frame, and asks for that frame now, from the faked setInterval
  button.remove()
  vi.useRealTimers()

  // without a frame this never settles: the limit below is the failure
  expect(await new Promise(requestAnimationFrame)).toBeGreaterThan(0)
}, 2000)
