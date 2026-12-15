import "@testing-library/jest-dom/vitest"
import { cleanup } from "@testing-library/react"
import { prepareAnnouncements } from "@ui-sdk/core"
import { afterEach, beforeEach } from "vitest"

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
