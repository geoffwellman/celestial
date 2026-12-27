// THE PICTURES OF A CALL WITH A RECORDING'S VERDICT (visuals.tsx VisualStrip, the Risk screen, Home and the Inbox): the
// sentence the recording says stands where a call with no picture says "no screenshots", and the builder's answer follows it.
import { render, screen } from "@testing-library/react"
import { expect, test } from "vitest"
import { VisualStrip } from "../visuals"

test("a strip whose pages are all the same says so in place of the no-screenshots line, with the builder's answer", () => {
  render(<VisualStrip label="celestial#592" visuals={[]} ui={true}
    qa={{ text: "No visible difference on these pages: home.", changed: [], same: ["home"], failed: [], builder: { line: "", pictures: 0, given: false, text: "Neither a picture nor a line was given." } }} />)
  expect(screen.getByText("No visible difference on these pages: home.")).toBeVisible()
  expect(screen.getByText("Neither a picture nor a line was given.")).toBeVisible()
  expect(screen.queryByText("Changes a UI - no screenshots or video yet")).toBeNull()
})

test("a strip gives the builder's line for its head", () => {
  render(<VisualStrip label="celestial#593" visuals={[]} ui={true}
    qa={{ text: "No visible difference on these pages: home.", changed: [], same: ["home"], failed: [], builder: { line: "The change is in the poller.", pictures: 0, given: true, text: "The builder's line: The change is in the poller." } }} />)
  expect(screen.getByText("The builder's line: The change is in the poller.")).toBeVisible()
})
