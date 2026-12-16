import { Popover, PopoverContent, PopoverDescription, PopoverTitle, PopoverTrigger } from "@ui-sdk/react/popover"
import type { ReactNode } from "react"

// The `?` beside a page's title: the how-to text that used to open the page as
// a paragraph. The page keeps one short line; the rest is here, one press away.
// The text stays in the page while closed, so a reader that lists the page's
// text still finds it.
export function PageHelp({ page, children }: { page: string; children: ReactNode }) {
  return (
    <Popover>
      <PopoverTrigger className="page-help" aria-label={`About ${page}`}>
        ?
      </PopoverTrigger>
      <PopoverContent className="page-help-body" keepMounted>
        <PopoverTitle>About {page}</PopoverTitle>
        <PopoverDescription render={<div />}>{children}</PopoverDescription>
      </PopoverContent>
    </Popover>
  )
}
