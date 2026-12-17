import { cleanup, render, screen } from "@testing-library/react"
import { afterEach, expect, test } from "vitest"
import { HostCard } from "../rail"
import { shellFeed } from "./fixture"

const GIB = 1073741824

afterEach(() => cleanup())

const boxWith = (disk: { free: number; used_pct: number; floor_gib: number; level: "ok" | "warn" | "bad" }) => ({ ...shellFeed().box, disk })
test("the rail's disk line says free GiB and the percent used, and its level in words when under the floor", () => {
  const { container } = render(<HostCard ws="all" box={boxWith({ free: 80 * GIB, used_pct: 75, floor_gib: 20, level: "ok" })} />)
  const line = container.querySelector(".disk")!
  expect(line).toHaveTextContent("Disk 80 GiB free · 75% used")
  expect(line).toHaveAttribute("data-level", "ok")
  expect(line).not.toHaveTextContent("floor")
})

test("under the box floor the rail's disk is amber and says it is under the floor", () => {
  const { container } = render(<HostCard ws="all" box={boxWith({ free: 15 * GIB, used_pct: 93, floor_gib: 20, level: "warn" })} />)
  const line = container.querySelector(".disk")!
  expect(line).toHaveTextContent("Disk 15 GiB free · 93% used · under the 20 GiB floor")
  expect(line).toHaveAttribute("data-level", "warn")
})

test("under 10 GiB the rail's disk is red and says so", () => {
  const { container } = render(<HostCard ws="all" box={boxWith({ free: 5 * GIB, used_pct: 98, floor_gib: 20, level: "bad" })} />)
  const line = container.querySelector(".disk")!
  expect(line).toHaveTextContent("Disk 5.0 GiB free · 98% used · under 10 GiB")
  expect(line).toHaveAttribute("data-level", "bad")
})

test("the host's name opens Hosts & spend", () => {
  render(<HostCard ws="all" box={boxWith({ free: 80 * GIB, used_pct: 75, floor_gib: 20, level: "ok" })} />)
  expect(screen.getByRole("link", { name: "box-1" })).toHaveAttribute("href", "/hosts")
})
