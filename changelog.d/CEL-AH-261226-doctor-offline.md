### Fixed

- `cel doctor` runs to its end when GitHub cannot be reached. One failed request for the newest release stopped it at its first heading, and an update that met this said doctor was red and pointed at findings that were not there. An update whose doctor does stop early now says that instead.
