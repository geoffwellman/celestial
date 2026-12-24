import { cleanup, render, screen, waitFor } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { afterEach, expect, test } from "vitest"
import type { Visual } from "../prs"
import { VisualStrip, noVisualsLine, thumbsOf } from "../visuals"

const picture = (name: string): Visual => ({ name, kind: "image", role: "shot", src: `/api/v2/pr-media?src=${name}` })
const clip: Visual = { name: "clip.webm", kind: "video", role: "shot", src: "/api/v2/pr-media?src=clip" }

afterEach(cleanup)

test("a call's pictures are thumbnails, and a video plays inline muted with controls", () => {
  const { container } = render(<VisualStrip label="widget#12" visuals={[picture("a.png"), clip]} ui />)
  expect(container.querySelectorAll("img.visual-tile")).toHaveLength(1)
  const video = container.querySelector("video") as HTMLVideoElement
  expect(video.muted).toBe(true)
  expect(video.controls).toBe(true)
})

test("the strip shows at most four thumbnails, and keeps a video past them", () => {
  const many = [picture("1.png"), picture("2.png"), picture("3.png"), picture("4.png"), picture("5.png"), clip]
  const shown = thumbsOf(many)
  expect(shown).toHaveLength(4)
  expect(shown).toContain(clip)
})

test("a call with no pictures says whether its PR changes a UI", () => {
  const { unmount } = render(<VisualStrip label="widget#12" visuals={[]} ui />)
  expect(screen.getByText("Changes a UI - no screenshots or video yet")).toBeTruthy()
  unmount()
  render(<VisualStrip label="widget#12" visuals={[]} ui={false} />)
  expect(screen.getByText("No UI change")).toBeTruthy()
  expect(noVisualsLine(null)).toBe("No screenshots or video for this change")
})

test("a thumbnail opens its picture large from the keyboard, steps to the next, and Escape closes it", async () => {
  const user = userEvent.setup()
  render(<VisualStrip label="widget#12" visuals={[picture("a.png"), picture("b.png")]} ui />)
  screen.getByRole("button", { name: "Open a.png of widget#12" }).focus()
  await user.keyboard("{Enter}")
  expect(await screen.findByRole("dialog")).toBeTruthy()
  expect(screen.getByText("widget#12 · 1 of 2")).toBeTruthy()
  screen.getByRole("button", { name: "Next picture" }).focus()
  await user.keyboard("{Enter}")
  expect(screen.getByText("widget#12 · 2 of 2")).toBeTruthy()
  await user.keyboard("{Escape}")
  await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
})

test("a visual over the size the route serves is named with its size, never drawn as a player", () => {
  const { container } = render(<VisualStrip label="widget#12" visuals={[{ name: "clip.webm", kind: "video", role: "shot", src: "/api/v2/pr-media?src=big", size: 26 * 1048576, too_large: true }]} ui />)
  expect(screen.getByText("video too large to show (26.0 MB): clip.webm")).toBeTruthy()
  expect(container.querySelector("video")).toBeNull()
  expect(screen.queryByText("Changes a UI - no screenshots or video yet")).toBeNull()
})

test("a PR still being read says so, and never that it has no pictures or that they are unavailable", () => {
  for (const visuals of [[], null]) {
    for (const ui of [true, false, null]) {
      const { container, unmount } = render(<VisualStrip label="widget#12" visuals={visuals} ui={ui} reading />)
      expect(container.textContent).toBe("Still reading this PR's details.")
      unmount()
    }
  }
  // the pictures from the list before stay, with the same line under them
  render(<VisualStrip label="widget#12" visuals={[picture("a.png")]} ui reading />)
  expect(screen.getByRole("button", { name: "Open a.png of widget#12" })).toBeTruthy()
  expect(screen.getByText("Still reading this PR's details.")).toBeTruthy()
})

test("a read that failed says pictures are unavailable, never that the PR has none", () => {
  render(<VisualStrip label="widget#12" visuals={null} ui />)
  expect(screen.getByText("Pictures unavailable")).toBeTruthy()
  expect(screen.queryByText("Changes a UI - no screenshots or video yet")).toBeNull()
  expect(screen.queryByText("No screenshots or video for this change")).toBeNull()
})
