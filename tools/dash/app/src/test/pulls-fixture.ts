import type { PullCard, PullsFeed } from "../prs"

// Fixture PRs for the Pull requests screen and the PR page: generic names only (the publication scan reads them).
export function card(over: Pick<PullCard, "repo" | "number"> & Partial<PullCard>): PullCard {
  return {
    ws: "alpha",
    title: `Change ${over.number}`,
    url: `https://example.invalid/pr/${over.number}`,
    branch: `CEL-${over.number}-change`,
    review: "REVIEW_REQUIRED",
    mergeable: "MERGEABLE",
    draft: false,
    checks: "pending",
    product: "widget",
    head: "a".repeat(40),
    ui: null,
    summary: null,
    risk: null,
    preview: null,
    visuals: [],
    visualsKind: null,
    item: null,
    criteria: [],
    state: "open",
    merged_at: null,
    closed_at: null,
    ...over,
  }
}

export function pulls(prs: PullCard[], over: Partial<PullsFeed> = {}): PullsFeed {
  return { at: "2026-12-17T08:00:00.000Z", workspaces: ["alpha"], state: "open", prs, loading: [], unavailable: [], reasons: {}, ...over }
}

export const PICTURE = { before: "/api/v2/pr-media?src=before", after: "/api/v2/pr-media?src=after", clip: "/api/v2/pr-media?src=clip" }
