### Fixed
- The risk checkpoint gives each workspace and each product its fair share of its time. One workspace whose forge never answers no longer stops the others from getting their outcomes read in the same run, and one product whose questions cannot be filed no longer keeps the other products in its workspace from getting their cards. The product that has waited longest for an explanation goes first, so a product that was last in line is first on the next run.
- The explanations a run asks the model for are counted over the whole run (five at most), across all products and workspaces. The count used to restart for each product, so a run could ask the model seven times.
- A product's open cards that cannot be read are named in the steward's log on every run they fail, and the owner is told once when the read fails on two runs in a row, and told again when it is cleared. A failed read used to skip that product silently.
- The decision mailbox's read error is reported as an error, not as "no decisions".
- An unreadable decision mailbox is raised to the owner once for its workspace, not once for each product.
- A workspace whose decision mailbox cannot be read sits the risk checkpoint's run out, so it no longer files the same risk card again every hour while it cannot see that card is open.
