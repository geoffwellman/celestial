import { screen } from "@testing-library/react"
import type { UserEvent } from "@testing-library/user-event"

// Opens a page the way a person does: the search in the rail, the page's name,
// then the page's row in the list.
export async function openFromPalette(user: UserEvent, page: string) {
  await user.click(screen.getByRole("button", { name: /Search or do/ }))
  await user.type(await screen.findByRole("combobox", { name: /Search pages/ }), page)
  await user.click(await screen.findByRole("option", { name: page }))
}
