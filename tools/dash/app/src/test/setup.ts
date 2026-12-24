import "@testing-library/jest-dom/vitest"
import { cleanup, configure } from "@testing-library/react"
import { prepareAnnouncements } from "@ui-sdk/core"
import { afterEach, beforeEach, vi } from "vitest"

// A find* waits this long for its element (testing-library's default is 1 s, wall clock). Each test file runs in a
// fresh worker, so its first find pays a cold first render: 0.84 s for the Pipelines screen on a box at load 10, and
// 1.2 s and 1.6 s in the suite's own run under three busy loops (34 finds in that run: median 0.58 s, 90th percentile
// 0.91 s). 5 s leaves more than three times the worst of those; a missing element still fails, only later.
configure({ asyncUtilTimeout: 5000 })

// jsdom draws every animation frame from one setInterval, which it starts when a frame is asked for and keeps until
// nothing waits. Started under fake timers and left there, it never ticks again and jsdom never starts another: every
// later frame in the file hangs, and with it whatever waits for one (the agent's act). So the frame under way is let
// finish before the real timers come back.
const FRAME_MS = 17
const useRealTimers = vi.useRealTimers.bind(vi)
vi.useRealTimers = () => {
  if (vi.isFakeTimers()) vi.advanceTimersByTime(FRAME_MS)
  return useRealTimers()
}

declare global {
  var __UI_SDK_STRICT__: boolean | undefined
}
globalThis.__UI_SDK_STRICT__ = true

HTMLElement.prototype.showPopover = function () {}
HTMLElement.prototype.hidePopover = function () {}
Element.prototype.getAnimations = () => []
Element.prototype.scrollIntoView = function () {}
Element.prototype.checkVisibility = () => true
Element.prototype.getClientRects = () => [] as unknown as DOMRectList
document.elementFromPoint = () => null
document.elementsFromPoint = () => []
globalThis.ResizeObserver ??= class {
  observe() {}
  unobserve() {}
  disconnect() {}
}
// the screen is wide unless a test says otherwise; the phone fold reads this
window.matchMedia ??= (query: string) =>
  ({ matches: false, media: query, addEventListener() {}, removeEventListener() {} }) as unknown as MediaQueryList
document.head.append(
  Object.assign(document.createElement("style"), {
    textContent: "[popover] { display: block !important }",
  })
)

// UI SDK's own live regions (role=status and alert, off the page) are made before each test and kept out
// of the role queries: a screen's status line is then the only status a test finds, whenever a list or the
// search announces its results. Each test starts without them.
beforeEach(() => {
  prepareAnnouncements(document)
  document.querySelectorAll("[data-ui-sdk-announcer]").forEach((node) => node.setAttribute("aria-hidden", "true"))
})
afterEach(() => {
  cleanup()
  document.querySelectorAll("[data-ui-sdk-announcer]").forEach((node) => node.remove())
})
