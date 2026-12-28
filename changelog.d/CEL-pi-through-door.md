### Fixed
- Once account pools are applied, pi agents are let through the gateway door. Pi sends its key as `x-api-key`, and the door read only `Authorization: Bearer`, so every pi agent would have been refused with 401.
