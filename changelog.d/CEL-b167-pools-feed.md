### Changed
- `cel gateway pools` (and the dashboard's Accounts and Home reads of it, every 30 s while a page is open) checks each mapped workspace's profile and review pool settings with one read per workspace instead of several per profile: on this box a read went from about 4.9 to 1.8 CPU-seconds.
