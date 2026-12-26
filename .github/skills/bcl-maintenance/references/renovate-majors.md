# Renovate major bumps that need manual work

One entry per package and major: what breaks, what to change, how it was confirmed.

## valkey chart 0.x to 1.x (`kube/charts/valkey`)

- Breaks: the chart fails the render: `dataStorage was replaced by persistence`.
- Change, in `values.yaml` and `ci/options-values.yaml`: `dataStorage.requestedSize` to `persistence.size`, `className` to
  `storageClass`, `persistentVolumeClaimName` to `existingClaim`, `keepPvc` to `keepOnUninstall`. The PVC name does not change
  (upstream `UPGRADE.md`).
- Confirmed: Charts job log of the Renovate PR.
