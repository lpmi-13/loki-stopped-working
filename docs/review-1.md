# Review: Find Out Why Loki Stopped Working

**Verdict: ready for publication**

The review found six issues and fixed them before this verdict. None of them was in the grading.

1. **The workstation text and the welcome message said that `logcli` was set up for the cluster.**
   It isn't: `logcli` talks to `http://localhost:3100` by default and needs a port-forward first.
   Both texts now say only that `logcli` is installed.
2. **Step 1 of `solution.md` showed an Alloy error that a learner can't see early on.**
   Alloy 1.22 logs nothing while it retries a batch. Its first log line is
   `final error sending batch, no retries left, dropping data`, about seven minutes after Loki goes
   down (17:13:25 to 17:20:15 on the second live run). The step now explains this and greps for the
   error instead of showing the last line.
3. **`solution.md` said that 80% of 1 GiB holds about 50 days of logs.** At 15 MiB a day it is
   about 55 days. This is now fixed.
4. **The `APP VERSION` column of `helm list` shows 3.6.20, while the image is 3.7.11.**
   `solution.md` now explains that the team's values pin the image.
5. **The retention docs link in Hint 4 pointed at `latest`.** It now points at the `v3.7.x` page,
   which matches the Loki version in the cluster.
6. **`solution.md` had an H1 title and no summary.** It now starts with a two-sentence summary and
   `<!--more-->`, like the sample solution.

A few small suggestions, none blocking:

- The name `loki-stopped-working` drops the title's verb. The `challenge-authoring` rule asks for a
  name that looks like a simplified title, such as `find-out-why-loki-stopped-working`. The remote
  slug `loki-stopped-working-73eaf26b` already exists, so renaming means creating a new challenge.
- Init takes about 114 s after `labctl challenge start` returns (161 s on the very first attempt,
  while the images were pulled). Together with the playground start, that is slightly above the
  plan's two-minute target. The learner can read the page meanwhile.
- `verify_wont_happen_again` accepts only retention. A learner who grows the claim to the 2Gi quota
  and argues that it lasts several months still fails. The check's hint ("this volume is full again
  in about N days") points the way, and the page says "for months", so the requirement is fair.

## Security

Nothing malicious or suspicious was found in the tasks, the startup scripts, the images or the
solutions. Nothing is downloaded at boot. Every image in the airgap set is pinned by digest, and
`helm`, `crane`, `logcli` and both charts are pinned by sha256. The inspection pod in
`solution.md` uses `busybox:1.38.0`, which is preloaded on the node.

## Learning value

The page says only that Loki stopped working. The cause (a full volume and no retention) appears
in no visible text, and the check descriptions name outcomes, never a mechanism. Hint 2 names
`readOnly: true`, which the policy's own error message also gives, and it helps with the
inspection, never with the fix. Hint 4 says that Loki keeps logs forever by default, but the
learner still has to find the setting, work out the size and deploy it the team's way. A learner
can't pass by following the text literally.

## Writing and authoring rules

- The tasks name `machine:` on every task (two machines). Only the init task sets
  `timeout_seconds` (480, for the cluster bring-up).
- `init_scenario_ready` confirms the broken baseline: Loki crash-loops with `no space left on
  device`, the volume is at least 99% used, and retention is off. The baseline means that no
  verification task can pass before the learner acts.
- `hint.sh` always exits 0. `failcheck_logs_kept.sh` exits 1 only when the data is gone for good.
- All four hint summaries use the `Hint N: Title` format. The `#completed` messages are one short
  sentence each.
- The scan for em dashes, semicolons in prose, "X, not Y", "exactly" and "reflex" found nothing in
  `index.md`, `solution.md` or `platform/README.md`.

## Live test (free-tier learner)

| Run | Play ID | Init | Initial state | `.solution.sh` | All tasks |
| --- | --- | --- | --- | --- | --- |
| 1 | `6b1adc2a4ff29c75eb88d04d` | passed in 114 s | `loki-0` in CrashLoopBackOff, PVC 512Mi, `--previous` logs show `no space left on device`, no verification task completed | passed in 156 s | completed |
| 2 | `6b1add7a6e3f1ffbfd95296f` | passed in 114 s | same | passed in 184 s | completed |

On run 1, after the solve, the following claims in `solution.md` were checked on the cluster:

- `chunks/index` holds 31 daily index tables.
- `curl localhost:3100/config | yq ...` prints `true` and `1w`.
- `helm list -n monitoring` shows `APP VERSION 3.6.20`.
- New shop logs arrive within seconds of the solve.

Before the review, on a non-free-tier attempt (`6b1ad9204ff29c75eb88370c`):

- `.solution.sh` passed in 193 s.
- As `oncall`, each of the following was denied with a readable message:
  - deleting the claim or its PV;
  - a 10Gi resize;
  - a pod that mounts the claim read-write;
  - a `hostPath` pod and `kubectl debug node`;
  - deleting the policy or editing the quota;
  - changing pods in `logging`, and `nodes/proxy`;
  - SSH to `cplane-01`.
- On a second attempt (`6b1adac16e3f1ffbfd94bbb5`), a StatefulSet init container that wiped
  `/var/loki` made `verify_logs_kept` fail for good 63 s later, with the failcheck message.

All attempts were stopped.
