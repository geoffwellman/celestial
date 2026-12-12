### Fixed
- `cel quota` as text answers as fast as `cel quota --json`. Each account and window was drawn with its own jq and date processes, so a box with a dozen accounts waited close to two seconds on a loaded machine; the stored reading is now drawn by one jq program and one clock read, however many accounts and windows it holds. The words, columns and reset times are unchanged.
- A reset or read time written with a space between the date and the clock (`2030-03-17 19:46:40Z`) is read as a time, as it already was for the `T` form.
