### Changed
- Hosts & spend: "Where work ran this week" counts the steps that ended in the week in open runs too, not only finished ones, so a long run no longer shows zero work all week. Each run's steps are read again only when the run has changed; the read cap is unchanged.
- Hosts & spend: "Sandboxes and accounts" (sandbox spend, account pool windows, the OpenRouter veto) is its own section below "This box in detail", not inside it.
- Hosts & spend: the box's "Agents" row shows the last count read with its age ("21 agents · 3 min ago") and is "?" only before any count has been read. The count is read behind the feed, so the feed does not wait on the slow roster, and it counts every workspace's agents on this box rather than following the page's workspace filter.
