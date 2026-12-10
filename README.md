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
  image/loki-lab/                  setup.sh, prepare-volume.sh, create-vg.sh,
                                   issue-oncall-kubeconfig.sh (cplane-01)
  image/bake/                      bake-history.sh (30 days of history at build time),
                                   trim-airgap-images.sh
  image/systemd/, k3s-config.yaml  units and k3s config for cplane-01
cluster/                           lvm-localpv values, StorageClass, namespaces, the shop,
                                   storage-loki-0 and lvmvolume-loki-0 (templates),
                                   k3s-early-rbac.yaml, guardrails/ (RBAC, policy, quota)
platform/                          the team's deploy files: ~/platform on dev-machine
tasks/                             graders, baked into cplane-01 at /opt/loki-lab-tasks
cmd/shop, cmd/history-gen, internal/shoplog, go.mod
docs/                              spike results and spike manifests
```

## How the scenario is built

Everything comes from the two images, so nothing is downloaded at boot. On `cplane-01`:

1. `loki-lab-vg.service` puts the blank second disk into volume group `lokivg`, before k3s starts.
2. k3s imports the images the scenario needs: Loki, lvm-localpv's node plugin, the shop (built with
   `crane append`), and pause, CoreDNS and metrics-server from a trimmed airgap tarball. The other
   images wait in `/opt/loki-lab/images`.
3. `loki-lab-setup.service` starts alongside k3s and runs `setup.sh` once. As soon as the API server
   answers, two tracks run at the same time:
   - `prepare-volume.sh` creates Loki's LV and restores the baked history into it. It then runs Loki
     on the node, straight from a mount of the Loki image, to push two canary lines (one flushed
     into a chunk, one left in the WAL) and a burst that fills the volume.
   - The cluster track applies the namespaces, lvm-localpv (rendered from its chart at build time),
     the StorageClass, the guard rails, and Loki's PV and claim, bound in advance to that LV. Once
     flannel is up, it applies lvm-localpv's node plugin and the shop. It also hands the `oncall`
     kubeconfig to `dev-machine`.
4. When both tracks are done, Helm installs Loki on the full volume, and the setup waits for the
   crash loop. It then records the PV, the LV UUID and the canaries, root-only.
5. The init task `init_scenario_ready` waits for that, checks the broken baseline, and prints the
   canaries for `verify_logs_kept`.
6. After that, `setup.sh` imports the other images, installs Alloy and starts lvm-localpv's
   controller, which is only needed to resize the volume. This takes about 9 s more.

## Boot time

The scenario is ready about 17 s after `cplane-01` boots, and the init task completes less than a
second later. The v1 image took about 85 s. The platform's own start comes on top: about 9 s when
the host has the images cached, and 40 to 60 s when it has to fetch them.

Most of the gain comes from settings that a production cluster wouldn't use:

- k3s runs without Traefik, ServiceLB, local-storage, the Gateway API CRDs, the Helm controller and
  the network policy controller. The controller manager's client limit is 200 requests/s, which
  saves about 5 s at boot.
- `setup.sh` applies copies of k3s's own RBAC for flannel and the cloud controller
  (`cluster/k3s-early-rbac.yaml`) as soon as the API server answers. k3s applies the originals
  about 4 s later, and flannel and the scheduler wait for them. The copies are deleted at the end.
- The volume is registered statically (an LVMVolume and a pre-bound PV). Nothing waits for the CSI
  provisioner, so lvm-localpv's controller can start after the scenario is ready.
- Images are unpacked in the background before their first container starts, and the images that
  the scenario doesn't need are imported after it.
- Pods are created only after flannel has written its subnet file. Earlier pods got no sandbox, and
  the kubelet retried them 10 to 14 s later.
- Loki runs on the node from a read-only mount of its image, and two pushers fill the volume.

A learner can notice a few side effects. The PV's name doesn't match the claim's UID. Alloy and
lvm-localpv's controller show up a few seconds after the challenge starts. The history's chunk files
carry the image build's modification times.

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
