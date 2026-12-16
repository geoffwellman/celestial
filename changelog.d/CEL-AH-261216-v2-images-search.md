### Fixed
- `cel sandbox provider-check --provider daytona` works on Daytona v2 again. It listed images with `GET /images`, which v2 now refuses (410 GONE); it now asks `GET /images/search?limit=200`. The output is the same. Building an image (`POST /images`) is unchanged.
