import { Button } from "@ui-sdk/react/button"
import { Dialog, DialogBackdrop, DialogContent, DialogDescription, DialogTitle } from "@ui-sdk/react/dialog"
import { useState } from "react"
import { tooLargeNote, visualLabel, visualRank, type QaNote, type Visual } from "./prs"

// THE PICTURES OF A PR'S CALL (the Risk screen, Home and the Inbox): up to four thumbnails at the top of the call, a video
// playing inline (muted, with controls), and a thumbnail opening its picture large in a dialog. Every source is the
// dashboard's own /api/v2/pr-media route (pulls.mjs), never a forge link. A visual over the size the route serves is named
// with its size instead, as the Pull requests screen names it. `null` means the pictures could not be read: never "none".
// `reading`: the PR is still being read, so what is here so far is not all there is, and nothing here is not "none".
export const STRIP_MAX = 4

// the risk-check cards the checkpoint files (asker `checkpoint`, group `checkpoint-labels:<product>`)
export const isRiskCard = (d: { asker?: string; group_key?: string }) =>
  d.asker === "checkpoint" && (d.group_key ?? "").startsWith("checkpoint-labels:")

// the thumbnails a strip shows: the first STRIP_MAX of the visuals, and the first video in place of the last one when
// the video lies past them and does not displace higher-priority evidence
export function thumbsOf(visuals: Visual[]): Visual[] {
  const shown = visuals.slice(0, STRIP_MAX)
  const video = visuals.find((v) => v.kind === "video")
  if (video && !shown.includes(video) && visualRank(video) <= visualRank(shown[STRIP_MAX - 1])) shown[STRIP_MAX - 1] = video
  return shown
}

// what a call with no picture says, naming whether the PR changes a UI at all
export function noVisualsLine(ui: boolean | null): string {
  if (ui === true) return "Changes a UI - no screenshots or video yet"
  if (ui === false) return "No UI change"
  return "No screenshots or video for this change"
}

export const READING_LINE = "Still reading this PR's details."

// the recording's sentence and the builder's answer for the head, in place of the equal pictures (the Risk screen, Home, the
// Inbox, a PR's card and its page all show them the same way)
export function QaLines({ qa }: { qa: QaNote }) {
  return (
    <>
      {qa.text && <p className="meta visuals-qa">{qa.text}</p>}
      {qa.builder.text && <p className="meta visuals-qa">{qa.builder.text}</p>}
    </>
  )
}

export function VisualStrip({ label, visuals, ui, reading = false, qa = null }: { label: string; visuals: Visual[] | null; ui: boolean | null; reading?: boolean; qa?: QaNote | null }) {
  const [open, setOpen] = useState<number | null>(null)
  const note = qa && (qa.text || qa.builder.text) ? <QaLines qa={qa} /> : null
  if (reading && !visuals?.length) return <p className="meta visuals-none">{READING_LINE}</p>
  if (visuals === null) return <p className="meta visuals-none">Pictures unavailable</p>
  if (visuals.length === 0) return note ?? <p className="meta visuals-none">{noVisualsLine(ui)}</p>
  const fits = visuals.filter((v) => !v.too_large)
  const large = visuals.filter((v) => v.too_large)
  const at = open === null ? null : fits[open]
  return (
    <div className="visuals" role="group" aria-label={`Pictures of ${label}`}>
      {note}
      {fits.length > 0 && (
        <ul className="visual-strip">
          {thumbsOf(fits).map((v) => (
            <li key={v.src}>
              {v.kind === "video" ? (
                <video className="visual-tile" src={v.src} muted controls preload="metadata" aria-label={`Video of ${label}: ${v.name}`} />
              ) : (
                <button type="button" className="visual-open" aria-label={`Open ${v.name} of ${label}`} onClick={() => setOpen(fits.indexOf(v))}>
                  <img className="visual-tile" src={v.src} alt="" loading="lazy" />
                </button>
              )}
              {visualLabel(v) && <span className="meta" title={v.head ?? undefined}>{visualLabel(v)}</span>}
            </li>
          ))}
        </ul>
      )}
      {large.map((v) => (
        <p key={v.src} className="meta visuals-large">
          {tooLargeNote(v)}: {[visualLabel(v), v.name].filter(Boolean).join(" · ")}
        </p>
      ))}
      {reading && <p className="meta">{READING_LINE}</p>}
      <Dialog open={at !== null} onOpenChange={(o) => !o && setOpen(null)}>
        <DialogBackdrop />
        <DialogContent className="visual-lightbox">
          {at && open !== null && (
            <>
              <DialogTitle>{at.name}</DialogTitle>
              <DialogDescription>
                {visualLabel(at) && `${visualLabel(at)} · `}{label} · {open + 1} of {fits.length}
              </DialogDescription>
              {at.kind === "video" ? (
                <video className="visual-large" src={at.src} controls preload="metadata" aria-label={`Video of ${label}: ${at.name}`} />
              ) : (
                <img className="visual-large" src={at.src} alt={`${at.name} of ${label}`} />
              )}
              {fits.length > 1 && (
                <div className="visual-nav">
                  <Button onClick={() => setOpen((open - 1 + fits.length) % fits.length)}>Previous picture</Button>
                  <Button onClick={() => setOpen((open + 1) % fits.length)}>Next picture</Button>
                </div>
              )}
            </>
          )}
        </DialogContent>
      </Dialog>
    </div>
  )
}
