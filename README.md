# Find Out Why Loki Stopped Working

An iximiuz Labs challenge (`loki-stopped-working`). Loki runs in a one-node k3s cluster, and its
512Mi volume is full. Loki crash-loops with `no space left on device`. The learner works from
`dev-machine` as a namespace-scoped on-call user. They have to get Loki working again without losing
its logs, and they have to turn on retention that fits the volume. The design is in
`plan-docs/BROKEN_LOKI_CHALLENGE_PLAN.md`, and `docs/spike-results.md` records where the build
departs from it and why.

## Layout

```text
challenges/loki-stopped-working/   index.md, solution.md, .solution.sh (pushed with labctl)
playground/iximiuz/                manifest.yaml, Dockerfile.cplane, Dockerfile.dev,
                                   build-rootfs-image.sh, publish.sh, test_publish.py
  image/loki-lab/                  setup.sh, create-vg.sh, issue-oncall-kubeconfig.sh (cplane-01)
  image/bake/bake-history.sh       bakes 30 days of history at build time
  image/systemd/, k3s-config.yaml  units and k3s config for cplane-01
cluster/                           lvm-localpv values, StorageClass, namespaces, the shop,
                                   storage-loki-0, guardrails/ (RBAC, policy, quota)
platform/                          the team's deploy files: ~/platform on dev-machine
tasks/                             graders, baked into cplane-01 at /opt/loki-lab-tasks
cmd/shop, cmd/history-gen, internal/shoplog, go.mod
docs/                              spike results and spike manifests
```

## How the scenario is built

Everything comes from the two images, so nothing is downloaded at boot. On `cplane-01`:

1. `loki-lab-vg.service` puts the blank second disk into volume group `lokivg`, before k3s starts.
2. k3s imports the airgap images, which include the shop image built with `crane append`.
3. `loki-lab-setup.service` runs `setup.sh` once. Each stage leaves a marker in `/var/lib/loki-lab`.
   - Stages 1 and 2 install lvm-localpv, the StorageClass, Alloy and the shop.
   - Stage 3 creates the claim `storage-loki-0` and restores the baked history into its LV. It then
     runs Loki on the node to push two canary lines (one flushed into a chunk, one left in the WAL)
     and a burst that fills the volume.
   - Stage 4 installs Loki with Helm and waits for the crash loop.
   - Stage 5 applies the guard rails and hands the `oncall` kubeconfig to `dev-machine`.
   - Stage 6 records the PV, the LV UUID and the canaries, root-only.
4. The init task `init_scenario_ready` waits for that, checks the broken baseline, and prints the
   canaries for `verify_logs_kept`.

## Building and publishing

Building needs Docker and `docker login ghcr.io` with a token that has `write:packages`.

```sh
# First publish: builds v1 of both images, creates the playground, and records its registered
# name in manifest.yaml and index.md, then pushes the content.
playground/iximiuz/publish.sh --create

# Every later image change: bumps vN-cplane and vN-dev together, updates the playground, pushes the content.
playground/iximiuz/publish.sh

# Content-only changes (index.md, solution.md, .solution.sh):
playground/iximiuz/publish.sh --content-only
```

New ghcr packages are private. Make `loki-lab-rootfs` public once, after the first push.
The graders are baked into `cplane-01`, so a grader change needs a new image.

`test_publish.py` checks `publish.sh` with stub `docker` and `labctl` commands. Run it on a
playground: `python3 -m unittest test_publish.py`.

## Testing

Start an attempt with `labctl challenge start loki-stopped-working-73eaf26b` and wait for
`init_scenario_ready`. Then run `.solution.sh` on `dev-machine` as `laborant`, and check that all
three tasks complete. The `labs-debug-challenge` and `labs-review-challenge` skills describe the
loop in detail.
