import type { Audit, Skill, SkillDetail, SkillsFeed, SkillSet } from "../skills"

// One skill row as `cel skills list --json` gives it; the fields a test does not
// care about keep their plain values.
export const skill = (over: Partial<Skill> & Pick<Skill, "name">): Skill => {
  const scope = over.scope ?? "box"
  const kind = over.kind ?? "learned"
  const inert = kind === "other" || scope === "off"
  return {
  description: `${over.name} does its one job`,
  kind: "learned",
  scope: "box",
  path: `/home/alpha/.omp/agent/managed-skills/${over.name}/SKILL.md`,
  editable: true,
  deletable: true,
  scopable: true,
  loaded_by: ["every agent"],
  workspaces: [],
  changed_at: "2026-12-12T09:00:00.000Z",
  learned: { created: "2026-12-01T10:00:00.000Z", projects: [] },
  set: null,
  off_in: [],
  offable: !inert,
  off_honoured_by: inert ? [] : scope === "box" ? ["omp"] : ["claude", "codex", "omp"],
  off_not_honoured_by: inert ? [] : scope === "box" ? [] : ["pi", "agy", "opencode"],
  ...over,
  }
}

// Every kind and every place a skill can be loaded: box, a workspace, a product,
// off, a set turned on in one workspace, plane and vendored (refreshed by
// cel update), and another tool's folder.
export const skills = (): Skill[] => [
  skill({ name: "widget-review", description: "Reviews a widget pull request", loaded_by: ["every agent"] }),
  skill({
    name: "gadget-notes",
    description: "Notes kept for the gadget workspace",
    scope: "workspace:beta",
    workspaces: ["beta"],
    loaded_by: ["beta's agents"],
  }),
  skill({
    name: "widget-recipe",
    description: "Steps the widget product agent follows",
    scope: "product:alpha/widget",
    loaded_by: ["widget's agents"],
    learned: null,
  }),
  skill({ name: "old-draft", description: "An idea kept for later", scope: "off", loaded_by: ["nobody (off)"] }),
  skill({
    name: "alpha-checklist",
    kind: "workspace",
    description: "Checklist for the alpha workspace",
    scope: "workspace:alpha",
    workspaces: ["alpha"],
    loaded_by: ["alpha's agents"],
    learned: null,
  }),
  skill({
    name: "tidy-tips",
    kind: "set",
    description: "A tip from the tidy set",
    scope: "set:tidy-set",
    workspaces: ["alpha"],
    loaded_by: ["agents in alpha"],
    editable: false,
    deletable: false,
    scopable: false,
    learned: null,
    set: "tidy-set",
  }),
  skill({
    name: "verify",
    kind: "plane",
    description: "Checks a change before it lands",
    loaded_by: ["every agent"],
    editable: false,
    deletable: false,
    scopable: false,
    learned: null,
  }),
  skill({
    name: "publish",
    kind: "vendored",
    description: "Publishes a page to the pages server",
    loaded_by: ["every agent"],
    editable: false,
    deletable: false,
    scopable: false,
    learned: null,
  }),
  skill({
    name: "shared-helper",
    kind: "other",
    description: "A helper kept in another tool's folder",
    scope: "other",
    loaded_by: ["another tool's agents"],
    editable: false,
    deletable: false,
    scopable: false,
    learned: null,
  }),
]

export const sets = (over: SkillSet[] = []): SkillSet[] =>
  over.length ? over : [{ set: "tidy-set", skills: ["tidy-tips"], workspaces_on: ["alpha"] }]

export const skillsFeed = (over: Partial<SkillsFeed> = {}): SkillsFeed => ({
  at: "2026-12-13T10:00:00.000Z",
  skills: skills(),
  sets: sets(),
  workspaces: [
    { name: "alpha", products: ["widget"] },
    { name: "beta", products: ["gadget"] },
  ],
  error: null,
  loading: [],
  ...over,
})

// 1,600 rows, the box's real size. Each has a name and description that search can
// find; "needle" sits past the first page, so a search that only read the shown
// rows would miss it.
export const bigFeed = (): SkillsFeed => {
  const rows: Skill[] = []
  for (let i = 1; i <= 1600; i++) {
    const n = String(i).padStart(4, "0")
    rows.push(
      skill({
        name: i === 1550 ? "deep-needle" : `skill-${n}`,
        description: i === 1550 ? "a far-down skill about lanterns" : `generated skill ${n} about widgets`,
        kind: i % 2 ? "learned" : "workspace",
        scope: i % 3 ? "box" : "off",
        loaded_by: i % 3 ? ["every agent"] : ["nobody (off)"],
        learned: null,
      }),
    )
  }
  return skillsFeed({ skills: rows })
}

export const skillDetail = (over: Partial<SkillDetail> & Pick<SkillDetail, "name">): SkillDetail => ({
  ...skill({ name: over.name }),
  text: `---\nname: ${over.name}\ndescription: ${JSON.stringify(over.description ?? `${over.name} does its one job`)}\n---\n\nSteps for ${over.name}.\n`,
  files: over.name === "widget-review" ? [{ path: "examples/pr.md", bytes: 120 }] : [],
  ...over,
})

// `cel skills audit --json` as the feed carries it: two of the learned skills not read in 60 days, one in the
// trash that an agent read again after it was moved there.
export const audit = (over: Partial<Audit> = {}): Audit => ({
  days: 60,
  at: "2026-12-17T09:00:00Z",
  reads: { since: "2026-10-01T00:00:00Z", scanned_at: "2026-12-17T08:00:00Z", covered_days: 77, logs: 410 },
  count: 2,
  learned: 4,
  cost: { per_token_chars: 4, box: { now: { count: 2, tokens: 5000 }, after: { count: 1, tokens: 2000 } }, agent: { now: 5200, after: 2100 } },
  unread: [
    { name: "old-draft", scope: "off", last_read: null, created: "2026-01-01T00:00:00Z", tokens: 1000 },
    { name: "gadget-notes", scope: "workspace:beta", last_read: "2026-09-01T00:00:00Z", created: "2026-01-01T00:00:00Z", tokens: 2000 },
  ],
  trash: [
    { name: "tidy-recipe", scope: "box", deleted_at: "2026-12-10T09:00:00Z", last_read: null, read_since: false },
    { name: "widget-steps", scope: "workspace:alpha", deleted_at: "2026-12-09T09:00:00Z", last_read: "2026-12-15T09:00:00Z", read_since: true },
  ],
  card: { id: "42", state: "open", count: 2, filed_at: "2026-12-01T00:00:00Z", moved: null },
  ...over,
})
