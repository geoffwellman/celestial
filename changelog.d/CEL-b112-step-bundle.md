### Fixed
- A sandboxed lane (`cel agent start solo --sandbox ...`, and a pipeline's one-time agent step in a sandbox) is given the product's own repo, never the workspace's. Before, the checkout was whatever git found around the lane's folder - the workspace repository, holding only its workspace.yaml - so the agent found no product code.
- A sandboxed agent starts from its repo's default branch, or from the base the run names: `cel agent start --sandbox` takes `--repo` (required when the product has several repos) and `--base-ref`; a pipeline step names its repo with `repo:`, and starts from the base its intake handed over.

### Added
- A one-time agent step on a sandbox can name the repo its agent works in (`repo:`); a product of several repos with no repo named is refused at start, saying which repos there are.
