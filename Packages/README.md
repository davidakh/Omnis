# Packages

- `mlx-swift-lm` — ml-explore/mlx-swift-lm 3.32.3, vendored so it can depend on the
  vendored `mlx-swift` below. The only change is the `mlx-swift` dependency in
  `Package.swift`.
- `mlx-swift` — PrismML-Eng/mlx-swift, `prism` branch at `2a673fa`, which adds the
  1-bit / ternary kernels the Bonsai models need. Vendored with its submodules because
  PrismML's `mlx-c` fork is gone from GitHub, so the branch can't be checked out:
  - `Source/Cmlx/mlx` — PrismML-Eng/mlx at `a10ad3b`
  - `Source/Cmlx/mlx-c` — ml-explore/mlx-c at `5616797` (the commit the fork pinned)
