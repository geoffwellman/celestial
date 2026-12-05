# herdr integration

`layouts/config.yml` holds the plane's generic herdr layouts (currently just
`worker`). `cel setup` links it into the workspace-manager plugin's config dir
for manual `herdr plugin action invoke` use. A workspace's own `layouts.yml`
holds its workspace-specific layouts.

`bin/capture-layout.py` captures a live pane tree back into layout YAML.
