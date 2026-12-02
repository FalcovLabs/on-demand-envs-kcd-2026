# Rolling out scale to zero

Scaling dev environments to zero changes how they behave: the first request after a stop waits for a start, and anything that needs the environment running all the time stops working. So the platform doesn't turn it on for everyone at once. It starts with the environments that ask for it (opt-in), and once that works, turns it on for every environment except those that ask to stay on (opt-out).

One boolean switches between the two. Each environment can also say what it wants, whatever the default.

## The settings

| Setting | Where | Values |
| --- | --- | --- |
| The platform's default | `scaleToZero.enabledByDefault` in `platform/dev-envs/values.yaml` | `false`: opt-in (the default). `true`: opt-out |
| One environment's choice | `scaleToZero` in `envs/<env>/app.yaml` | `enabled`, `disabled`, or no line: the default decides |

| `enabledByDefault` | `scaleToZero: enabled` | no line | `scaleToZero: disabled` |
| --- | --- | --- | --- |
| `false` (opt-in) | scales to zero | runs all the time | runs all the time |
| `true` (opt-out) | scales to zero | scales to zero | runs all the time |

```mermaid
flowchart LR
  A["envs/&lt;env&gt;/app.yaml"] --> B{scaleToZero?}
  B -- enabled --> Y[scales to zero]
  B -- disabled --> N[runs all the time]
  B -- no line --> C{"enabledByDefault<br/>in platform/dev-envs/values.yaml"}
  C -- true --> Y
  C -- false --> N
```

The ApplicationSet in `platform/dev-envs/applicationset.yaml` applies the rule. Argo CD can't read `values.yaml`, so the chart in that folder writes the default into it when it renders it.

Two more settings say what starts and stops an environment that scales to zero. They don't change which environments do.

| Setting | Where | Values |
| --- | --- | --- |
| The platform's default | `scaleToZero.defaultMethod` in `platform/dev-envs/values.yaml` | `onDemand` (the default) or `cron` |
| One environment's choice | `scalingMethod` in `envs/<env>/app.yaml` | `onDemand`, `cron`, or no line: the default decides |

| | `onDemand` | `cron` |
| --- | --- | --- |
| Starts | on the first request | at the start of the schedule |
| Stops | when requests stop, after `cooldownPeriod` | at the end of the schedule, after `cooldownPeriod` |
| A request while stopped | gets the waiting page, and starts it | gets an error, and starts nothing |
| Runs with nobody using it | a few minutes | the whole schedule |
| KEDA resources | `InterceptorRoute`, `ScaledObject`s, `ReferenceGrant`, the waiting page | `ScaledObject`s |
| Route | through the interceptor | straight to the app |

## What an environment that scales to zero gets

Every environment has one Application, `env-<env>`. For an environment that doesn't scale to zero, it deploys the app's chart and nothing else. For one that does, with the method `onDemand`, it also gets:

- a second source, `platform/dev-envs/scale-to-zero/` with `apps/<app>/scale-to-zero.yaml`: the `InterceptorRoute`, a `ScaledObject` per Deployment, the `ReferenceGrant` in `keda`, and the ConfigMaps of the waiting page. Two charts, so the app's chart knows nothing about KEDA;
- its route through the KEDA HTTP add-on's interceptor: `platform/dev-envs/interceptor-route.yaml` is added to the app's values;
- the label `on-demand-dev-envs/scale-to-zero=enabled` on its namespace and its Application. Every other environment has `disabled`. An environment that scales to zero also has `on-demand-dev-envs/scaling-method`, `onDemand` or `cron`.

Postgres hibernation and the stop record for the waiting page follow by themselves: both react to KEDA stopping the Deployments, which never happens in an environment that runs all the time.

To see which environments scale to zero:

```
kubectl get namespaces -L on-demand-dev-envs/scale-to-zero -L on-demand-dev-envs/scaling-method -l on-demand-dev-envs/environment
kubectl -n argocd get applications -L on-demand-dev-envs/scale-to-zero
```

An app can scale to zero only if it has an `apps/<app>/scale-to-zero.yaml`, which names the Service that receives its requests and the Deployments that start and stop with them. `make lint` refuses an environment that would scale to zero without it.

## Step 1: opt-in, with volunteers

`enabledByDefault: false`, as the repository comes. Nothing scales to zero until an environment asks.

1. Pick an environment whose team agrees to try it.
2. Add `scaleToZero: enabled` to its `envs/<env>/app.yaml`, open a pull request, and read the Argo CD diff comment: the environment's route moves to `keda-add-ons-http-interceptor-proxy`, and its KEDA resources appear in `env-<env>`.
3. Merge. Argo CD creates the KEDA resources and moves the route in the same sync.
4. Let the team use it for a while, and check with them:
   - the first request after a stop shows the waiting page, then the app, within the times in the README's "Timings" table;
   - the app survives being stopped and started: it reconnects to its database, keeps no state only in memory, and has no background job that must run all the time;
   - nothing keeps it awake by accident: an open tab polling the app, a health check, a monitoring probe or a CI job sends requests often enough to keep it running.

`make env` writes the line commented out in every new environment's `app.yaml`, so a team only has to remove the `#`.

## Step 2: opt-out, for everyone

Once the pilot environments behave, turn it on by default.

1. List the environments that must stay on, and add `scaleToZero: disabled` to their `app.yaml`. Environments whose app has no `scale-to-zero.yaml` need it too: `make lint` says which.
2. Set `enabledByDefault: true` in `platform/dev-envs/values.yaml`, in the same pull request.
3. Read the diff comment: every environment without a `scaleToZero` line gets its KEDA resources, and its route moves to the interceptor. Those with `disabled` don't change.
4. Merge. From then on, every new environment scales to zero unless its `app.yaml` says otherwise.

Who may write `scaleToZero: disabled` is a decision for the platform team, for example through a review rule on `envs/`. Enforcing it with a Kyverno policy on the namespace label is on the README's to-do list.

## From a schedule to on demand

A schedule is a common first step, because nothing changes for a team during working hours. It stops the environment at night and at the weekend, but not while it's idle during the day. To see how much that is, then move the environment to on demand:

1. Set `scaleToZero: enabled` and `scalingMethod: cron` in its `app.yaml`, and push.
2. During working hours, with nobody using it, run `make idle NAME=<env>`: it shows how long the environment has been running, and when it last got a request. It reads the app's access log, so it doesn't look further back than the start of the pod.
3. Set `scalingMethod: onDemand`, and push. Argo CD applies it within about 3 minutes; Refresh in its UI makes it look right away. In one sync, it creates the `InterceptorRoute`, changes the trigger of the `ScaledObject`s and moves the route.
4. With no request, the environment stops within a few minutes. Open it again: the waiting page shows, and it starts.

The other direction, from `onDemand` to `cron`, works the same way. Requests can fail for a few seconds while the route moves.

## Stopping an environment from scaling to zero

Set `scaleToZero: disabled` in the environment's `app.yaml` and merge. The diff comment shows its route moving back to the frontend and its KEDA resources going away. The next sync does both: the ScaledObjects are pruned, and the Deployments get their pod back (`restoreToOriginalReplicaCount`).

This relies on `prune: true` on the environment's Application, which the ApplicationSet sets. If someone turned it off by hand, the ApplicationSet leaves it off (`ignoreApplicationDifferences`), and the KEDA resources stay until a sync with prune. The Application then shows them as out of sync, "requires pruning": sync it with prune in the Argo CD UI, or turn prune back on. Until then the environment is stuck: its route no longer goes through the interceptor, so nothing starts it again.

Switching back from opt-out to opt-in works the same way for every environment without a `scaleToZero` line.
