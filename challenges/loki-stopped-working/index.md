---
kind: challenge

title: Find Out Why Loki Stopped Working

description: |
  Loki in a Kubernetes cluster has stopped working, and the team needs it back without losing the logs it already holds.
  Investigate the failure step by step, from the namespace down to the root cause, and fix it for good.

categories:
  - kubernetes

tagz:
  - loki
  - troubleshooting
  - persistent-volumes
  - helm

difficulty: medium

createdAt: 2026-12-10
updatedAt: 2026-12-11

playground:
  name: loki-stopped-working-c0ea8a6d

tasks:
  init_scenario_ready:
    machine: cplane-01
    init: true
    user: root
    timeout_seconds: 480
    run: |
      /opt/loki-lab-tasks/wait_scenario.sh

  verify_loki_serving:
    machine: cplane-01
    user: root
    needs:
      - init_scenario_ready
    run: |
      /opt/loki-lab-tasks/verify_loki_serving.sh
    hintcheck: |
      /opt/loki-lab-tasks/hint.sh verify_loki_serving

  verify_logs_kept:
    machine: cplane-01
    user: root
    needs:
      - init_scenario_ready
      - verify_loki_serving
    env:
      - CANARIES=x(.needs.init_scenario_ready.stdout)
    run: |
      /opt/loki-lab-tasks/verify_logs_kept.sh
    failcheck: |
      /opt/loki-lab-tasks/failcheck_logs_kept.sh
    hintcheck: |
      /opt/loki-lab-tasks/hint.sh verify_logs_kept

  verify_wont_happen_again:
    machine: cplane-01
    user: root
    needs:
      - verify_logs_kept
    run: |
      /opt/loki-lab-tasks/verify_wont_happen_again.sh
    hintcheck: |
      /opt/loki-lab-tasks/hint.sh verify_wont_happen_again

vars:
  # Resolves to "completed" once the first check passes. It gates Hint 4.
  LOKI_SERVING: x(.tasks.verify_loki_serving.status)
---

The platform team of a small online shop runs Loki in a one-node k3s cluster.
Alloy collects the logs of the shop's services and ships them to Loki,
and the team reads them with `logcli` whenever an order goes wrong.

This morning, the team noticed that Loki had stopped working.
You are on call, and your team lead sends you this message:

> Loki in our cluster stopped working. Find out why, and get it working again.
> Don't lose the logs it already holds, because we still need them.
> And make sure that the same thing doesn't happen again next month.

Start with the basic checks, and let each finding decide the next step.
Note down each step as you go, then compare your notes with the solution when you are done.

## Your workstation

You work from `dev-machine`.
Its `kubectl`, `helm` and `k9s` are set up for the cluster as the on-call user `oncall`, and `logcli` is installed too.
That user can read the cluster (Secrets only in the `monitoring` namespace) and is an admin of the `monitoring` namespace,
but it isn't a cluster admin.
You can't log in to the cluster's node, which is also common with managed Kubernetes services.

The team deploys Loki with Helm from the files in `~/platform`, and its `README.md` explains how.

## The checks

The first check passes when Loki accepts new logs and serves them again.

::simple-task
---
:tasks: tasks
:name: verify_loki_serving
---
#active
Checking whether Loki serves logs again...

#completed
Loki accepts and serves logs again.
::

The second check passes when the logs that Loki held before the outage can be queried again.
Losing those logs can't be undone: if they are gone, this check fails, and you need to restart the challenge.

::simple-task
---
:tasks: tasks
:name: verify_logs_kept
---
#active
Checking whether the logs from before the outage are still there...

#completed
The logs from before the outage are all there.
::

The last check passes when Loki can keep running for months without running into the same problem.

::simple-task
---
:tasks: tasks
:name: verify_wont_happen_again
---
#active
Checking whether Loki can keep running from here...

#completed
Loki is ready for the months ahead.
::

::hint-box
---
:summary: "Hint 1: A pod that keeps restarting"
---

When a container keeps restarting, its current logs often show only the start of the next attempt.
The reason why it stopped is usually in the logs of the previous container, and `kubectl logs` has a flag that shows them.
While the pod's status is `Error`, the container that crashed is still the current one, so its logs are there without the flag.
::

::hint-box
---
:summary: "Hint 2: Looking at Loki's files"
---

You can't `kubectl exec` into a container that keeps crashing, and Loki's image has no shell anyway.
Another pod can mount the same PersistentVolumeClaim, though.
The cluster only allows such pods to mount the claim read-only, with `readOnly: true` on the container's volume mount.
::

::hint-box
---
:summary: "Hint 3: The claim's StorageClass"
---

Whether a PersistentVolumeClaim can be expanded in place depends on its StorageClass.
Look at the class that the claim uses before you plan anything bigger.
::

::conditional{var=LOKI_SERVING}
Hint 4 appears here when the first check passes.

#completed
:::hint-box
---
:summary: "Hint 4: Why did it happen in the first place?"
---

By default, Loki keeps every log line forever.
Read about the compactor in [Loki's retention docs](https://grafana.com/docs/loki/v3.7.x/operations/storage/retention/),
then work out how many days of logs the space can hold.
The hint of the last check tells you how fast the logs grow.
:::
::

When all three checks pass, compare your notes with the solution.
It walks through the investigation in order and explains which quick fixes would lose data.
