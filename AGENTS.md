# AGENTS.md

Demo repository for a talk at KCD Suisse Romande (10 December 2026): Kubernetes dev environments that cost no compute while nobody uses them. Real traffic scales them, not a schedule. (A schedule is there too, as `scalingMethod: cron`, to show the difference on stage.) People clone the repo after the talk and run it in their own AWS account, so everything must work for a stranger, and nothing may depend on our accounts.

[README.md](README.md) explains how the demo works and the everyday procedures: adding or removing a component, an environment or an app, publishing images, and where versions and timings live. This file adds what an agent needs on top of it.

## Commands

- The Makefile is the interface, and `make help` lists the targets. Use a target instead of the `tofu`, `helm` or `kubectl` commands it wraps. If a target is missing, add it to the Makefile.
- The OpenTofu binary is `tofu`, never `terraform`.
- `make lint` checks OpenTofu formatting and validation, the Helm charts, the Kustomize folders, the shell scripts and the values copied from the Makefile, and every rule under "Never" that a tool can check. CI runs it on every pull request; run it before you push. When a new rule can be checked by a tool, add the check to `make lint` instead of only writing the rule here.
- `make hooks` turns on this clone's pre-commit hook, which looks for AWS account IDs and your `DOMAIN` in what is about to be committed.
- `platform/root/diff.sh <base checkout> <checkout> <empty output dir>` renders what Argo CD would deploy, compared with another checkout, without a cluster. Pull requests get the same diff as a comment. It renders the way the ApplicationSets do, so change it together with them.
- `make env NAME=<env> [APP=<app>]` only writes `envs/<env>/`. Nothing reaches a cluster until it's pushed.
- `make demo-reset` and `make local-up` aren't implemented yet and stop with an error. `make destroy` hasn't been tested end to end.

## Ask first, every time

One approval covers one command, not the rest of the session.

- Anything that costs money or changes the EKS cluster: every `make` target except `help`, `lint`, `hooks`, `env`, `plan`, `watch` and `local-*`; `tofu apply` and `tofu destroy`; `helm install`, `upgrade` and `uninstall`; `kubectl apply`, `delete`, `patch`, `annotate` and `scale`.
- Sending requests to a dev environment: a cold start can launch a Karpenter node.

Read-only commands (`make plan`, `kubectl get`, `describe`, `logs`) are fine, and so is anything on a local kind cluster.

## Never

Where a tool checks a rule, the rule says which one. When a check fails, fix the change, not the check. If you think the check itself is wrong, say so instead of changing it.

- Commit OpenTofu state (`*.tfstate`), `.terraform/`, kubeconfigs (`.kube/`), `local.mk`, AWS account IDs, ARNs, real domain names or secrets. `.gitignore` keeps those files out. `make lint` and the pre-commit hook reject AWS account IDs and the `DOMAIN` in your `local.mk`. No tool looks for secrets such as API tokens, so never write one in a file. Settings that differ per person go in `local.mk` (see `local.mk.example`), in SSM Parameter Store, or in the Argo CD cluster Secret that `make platform` writes.
- Use `latest`, an unpinned chart, or a version range. `make lint` checks the charts, image tags, Dockerfiles, the Gateway API release URL, and the module and provider versions in `infra/eks/`.
- Use vendor products or EKS Auto Mode: CNCF and open-source projects only. Auto Mode doesn't support another CNI, and it hides Karpenter, which the talk shows. The repo uses OpenTofu because Terraform 1.6 and later is under the BSL, not an open-source licence. `make lint` rejects Auto Mode (`compute_config`).
- Add features to the demo app (`apps/qna-board/`) unless asked. It stays simple on purpose.
- Run `helm upgrade`, `rollback` or `uninstall` on the `cilium` or `gateway-api-crds` releases, or delete their Helm records. They record OpenTofu's first install, and without them OpenTofu would install both again. `.claude/settings.json` makes Claude Code refuse these commands in their usual forms. That isn't a security boundary, and other agents don't read that file.
- Remove `applicationsSync: create-update` or `preserveResourcesOnDeletion: true` from an ApplicationSet. On 21 November 2026, without them, an ApplicationSet that briefly generated no Application made Argo CD delete itself, Cilium and Karpenter. `make lint` checks every ApplicationSet. The one exception is `platform/dev-envs/previews.yaml`, which must delete the preview of a closed pull request. It is safe only while it creates nothing but previews: never add another generator or another kind of Application to it.
- Set a CNPG `Cluster`'s `spec.instances` to `0`: the controller rejects it. Postgres scales to zero with the annotation `cnpg.io/hibernation=on`, which the policy in `platform/postgres-hibernation` sets. `make lint` checks each environment as Argo CD renders it.
- Add a `replicas` field to an app's Deployments: Argo CD's self-heal would undo the count KEDA sets. `make lint` checks each environment as Argo CD renders it.
- Set `cnpg.io/hibernation` in an app's chart: Argo CD's self-heal would undo the value the policy sets. `make lint` checks each environment as Argo CD renders it.

## Where things go

- AWS resources live only in `infra/eks/`, created by OpenTofu. Argo CD deploys everything inside the cluster from Git, except the EKS add-ons (CoreDNS, EBS CSI driver, Pod Identity agent). OpenTofu installs Cilium and the Gateway API CRDs once, from their files in `platform/`: change them there, not in `infra/eks/`.
- AWS resources that cluster components use, such as Karpenter's IAM roles and queue, have fixed names derived from the cluster name, so manifests in `platform/` never need values from OpenTofu's outputs.
- Argo CD deploys `GIT_REPO_URL` at `GIT_REVISION` (default: origin and the current branch), so a change reaches the cluster only once it's pushed. `make platform` stores both in the cluster; run it again to switch branches. After a switch, Argo CD may read the old commit for a few minutes, so check that the Applications show the new one before relying on it.
- Each folder under `platform/` with an `app.yaml` becomes one Application. Start from the closest example: `platform/keda/` (public chart), `platform/gateway/` (our own chart) or `platform/gateway-api/` (Kustomize). The comments in `platform/root/applicationset.yaml` explain every `app.yaml` key.
- `platform/eks/` is deployed only on EKS, `platform/dns/` only on EKS with a domain, and `platform/previews/` only on EKS with `PREVIEWS=true`. Everything else in `platform/`, `apps/` and `envs/` must run unchanged on a local kind cluster, so AWS-only settings go in `platform/eks/`.
- A component takes values only from its own folder. The one exception is the cluster's domain, through `domainParameter`, `domainPrefix` and `domainValues` in `app.yaml`.
- Pin each version in one place, the one listed in the README under "Where versions live". Provider constraints in `infra/eks/*.tf` must be literals, and `.terraform.lock.hcl` is committed. OpenTofu keeps Terraform's file and directory names (`.terraform/`, `.terraform.lock.hcl`, `*.tfstate`), so those names aren't leftovers.
- Argo CD can't read the Makefile or `versions.env`, so the values it needs from them (cluster name, AMI alias, region, SSM prefix, ExternalDNS owner ID, Argo CD's host prefix) are written out again where they're used. A `check_value` line in the Makefile's `lint` target checks each one. Change every copy of a value together, and add a `check_value` line for a new one.
- Every always-on component tolerates the system taint `CriticalAddonsOnly` and has the node affinity `karpenter.sh/nodepool DoesNotExist`. A new platform component needs both, because one platform pod on a Karpenter node keeps that node running forever. Only dev environments run on Karpenter nodes. Neither setting changes anything on kind.
- All always-on components share the system nodes, which have a pod limit (`maxPods` in `infra/eks/nodes.tf`). Keep their replica counts low: the HTTP add-on already runs fewer than its chart's defaults.
- The app's chart knows nothing about KEDA. An environment's scale-to-zero resources come from the chart in `platform/dev-envs/scale-to-zero/`, filled from `apps/<app>/scale-to-zero.yaml`. Whether an environment gets them is `scaleToZero` in its `app.yaml`, or `scaleToZero.enabledByDefault` in `platform/dev-envs/values.yaml` (opt-in or opt-out, [docs/scale_to_zero_rollout.md](docs/scale_to_zero_rollout.md)). What starts and stops it is `scalingMethod`, or `scaleToZero.defaultMethod` there (`onDemand` or `cron`). Keep `platform/root/diff.sh` and the lint checks in step with that rule.

## Looks wrong, but is deliberate

Routing and scaling:

- With `scalingMethod: cron`, an environment has no `InterceptorRoute`, `ReferenceGrant` or waiting page, and its route goes straight to the frontend. The other bullets here are about `onDemand`.
- An environment's `HTTPRoute` points at `keda-add-ons-http-interceptor-proxy` in the `keda` namespace, port 8080, not at the frontend. If it pointed at the frontend, the interceptor would never see a request, and nothing would scale up.
- Each environment's `ReferenceGrant` is in the `keda` namespace, because a grant must be in the namespace of the Service it opens. The scale-to-zero chart creates one per environment.
- The backend has no route on the environment's host. The frontend's nginx passes `/api` to it, so every request from a browser reaches the interceptor as frontend traffic. The frontend's and the backend's `ScaledObject`s use the same `external-push` trigger, on the `InterceptorRoute` named after the frontend Service, so the backend starts with the frontend, not after it. The backend retries its database connection and stays unready until Postgres answers.
- The backend's `ScaledObject` has a second trigger, `kubernetes-workload`, which counts the analytics CronJob's pods (`jobs` in `apps/qna-board/scale-to-zero.yaml`); the frontend's doesn't. The job calls the backend directly, so the interceptor never sees it, and a batch job can go minutes without a request. While its pod exists, Pending or Running, the backend runs, and Postgres with it, while the frontend stays at zero. Pods in phase `Succeeded` or `Failed` don't count, so the finished pods the CronJob keeps don't hold the backend up. Don't send the job through the interceptor, and keep its `activeDeadlineSeconds`: a pod that never ends would keep the backend and Postgres running. Tested on kind on 5 December 2026.
- An entry point (`entryPoints` in `apps/<app>/scale-to-zero.yaml`) is a host of its own, `<env>-<name>.<domain>`, with its own `InterceptorRoute` and an `external-push` trigger on the Deployments it lists, not a path on the environment's host. With a path such as `/api`, the browser's calls to `/api` would count for the backend's route only, and the frontend would stop under someone still using the page. Its `InterceptorRoute` answers a JSON 503 with `Retry-After` instead of the waiting page, because its clients are programs; holding their requests would fail once a cold start outlasts the interceptor's `readinessTimeout`. The app's chart and the scale-to-zero chart each derive the host from `host`, and `make lint` checks that the route and the `InterceptorRoute`s name the same hosts. Tested on kind on 6 December 2026.
- Environments use `InterceptorRoute` and their own `ScaledObject`s, not `HTTPScaledObject`, which most tutorials show and which is deprecated since HTTP add-on 0.14. Each `InterceptorRoute` is in sync wave -1, so it exists before its `ScaledObject`s. Created before it, KEDA falls back to a CPU metric, and the Deployment never starts from zero.
- Nothing else in an environment's Application may have a sync wave. Argo CD waits for the resources of a wave to be healthy before it starts the next one, but not after the last one. With the `ScaledObject`s in wave 1, a sync of a stopped environment waited for its hibernated Postgres until someone opened the environment, and an app that couldn't start never got its `ScaledObject`s. An `InterceptorRoute` has no health check, so wave 0 doesn't wait for anything. `make lint` checks each environment as Argo CD renders it. Tested on kind on 1 December 2026.
- Each environment's ConfigMap `environment-status` is created with an empty `status.json`, and the dev-envs ApplicationSet tells Argo CD to ignore its `data` (`ignoreDifferences` with `RespectIgnoreDifferences`). A Kyverno policy (`platform/environment-status`) writes it when the environment stops, and self-heal would otherwise empty it. It has to be written at the stop: KEDA's `lastActiveTime` changes about a second after a new request, before the waiting page can ask for it.
- Each `InterceptorRoute` scales on `requestRate` as well as `concurrency`. The waiting page answers in about a millisecond, and the scaler samples the requests in progress only twice a second, so with `concurrency` alone a visit to the waiting page would never start the environment.
- Don't scale on Hubble L7 metrics or Envoy upstream metrics. Both were tried, and neither fires while the Deployment is at zero, because Envoy returns a 503 without passing the request on.
- Postgres doesn't hibernate on a timer. The Kyverno policy in `platform/postgres-hibernation` runs whenever a Deployment in an environment changes, and sets `cnpg.io/hibernation` from the replica counts. So Postgres starts with the first Deployment KEDA starts, for requests or for a job, and stops when KEDA has stopped them all, after the same `cooldownPeriod`.
- The policy's `failurePolicy` is `Ignore`, because its webhook is in the path of every change KEDA makes to a Deployment: with `Fail`, a Kyverno outage would stop environments from starting. The cost: a start or stop that happens while Kyverno's admission controller or CloudNativePG's operator is down doesn't change the annotation. Kyverno retries for a few seconds only, and nothing checks again until the next change. Tested on kind on 25 November 2026.
- Kyverno checks a policy's CEL when the policy is applied, and `make lint` doesn't. Before pushing a change to the policy, apply it with `kubectl apply -k platform/postgres-hibernation --dry-run=server` on a kind cluster that runs Kyverno, or Argo CD's sync will fail.

OpenTofu and the first install:

- Everything OpenTofu installs in the cluster must plan before the cluster exists, or a fresh `make up` fails at the plan. Use `helm_release` or the kubernetes provider's typed resources (such as `kubernetes_config_map_v1`), never `kubectl_manifest` or `kubernetes_manifest`. This is why the Gateway API CRDs go through the local chart `infra/eks/charts/gateway-api-crds/`. Don't rename or move that chart: OpenTofu's state stores its path.
- The `helm_release` resources for Cilium and the Gateway API CRDs have `ignore_changes = all`: OpenTofu installs them once, and Argo CD makes every later change. Their `app.yaml` sets `migrateFieldsFrom: terraform-provider-helm`, so that Argo CD can take over the fields OpenTofu's Helm provider set.
- Cilium reads the API server's address from the ConfigMap `kube-system/kubernetes-api-endpoint` (`k8sServiceHostRef`), which OpenTofu writes. `k8sServiceHost: auto` doesn't work, because it needs Helm's `lookup`, which Argo CD doesn't support. Without the ConfigMap, Cilium pods can't start, and `make up` writes it again.
- Argo CD manages itself. `make platform` (`platform/argocd/bootstrap.sh`) installs it once with `helm template | kubectl apply`, leaving no Helm release on purpose, and skips that step once the `argocd` Application exists.

Argo CD:

- Hubble's certificates come from a CronJob (`hubble.tls.auto.method: cronJob`). With the chart's default, every render creates new certificates, which Argo CD would show as a change at every refresh.
- The Gateway API CRDs have `Prune=false,Delete=false`, because deleting a CRD deletes every Gateway and HTTPRoute.
- To delete a component, remove its folder from Git first, then delete its Application in the Argo CD UI with a cascading propagation policy. In the other order, the ApplicationSet creates the Application again.
- The templates in `platform/root/templates/` and `platform/dev-envs/templates/` load their ApplicationSet with `.Files.Get`. Otherwise Helm would try to fill in the ApplicationSet's own Go templates. The dev-envs one then replaces the placeholders `SCALE_TO_ZERO_DEFAULT` and `SCALING_METHOD_DEFAULT` with the settings from `values.yaml`, because Argo CD can't read that file. Don't write those words anywhere else in the ApplicationSet file, comments included.
- An environment that scales to zero has one Application with two sources: its app's chart and `platform/dev-envs/scale-to-zero/`. Two charts, so the app's chart knows nothing about KEDA; one Application, so when the environment stops scaling to zero, the sync that moves its route back also prunes its KEDA resources. That needs `prune: true` on the Application.
- Every ApplicationSet has `ignoreApplicationDifferences` on `/spec/syncPolicy/automated`, so automated sync turned off by hand on one Application stays off while someone tries a change with kubectl. A change to `automated` in a template therefore reaches new Applications only. `make lint` checks every ApplicationSet.
- Every Application uses `ServerSideApply`, `SkipDryRunOnMissingResource` and retries. Some CRDs are too large for client-side apply, and `dev-nodepool` uses CRDs from the `karpenter` Application, which may sync later.

Previews of pull requests:

- A preview's chart, values and KEDA resources come from the branch the cluster deploys, not from the pull request. Only its images do: `.github/workflows/qna-board-preview.yaml` tags them with the pull request's last commit, and `platform/dev-envs/previews.yaml` passes that commit (`head_sha`) as `imageTag`. A chart from the pull request would let anyone who gets the label deploy any resource, anywhere in the cluster, with Argo CD's rights, under the `default` project. Don't take a preview's chart or values from the pull request.
- The workflow builds from the pull request's last commit, not from the merge commit GitHub checks out by default, because the ApplicationSet only knows the former.
- Nothing deletes the images built for previews: public packages cost nothing on GitHub.
- The template in `previews.yaml` repeats the one in `applicationset.yaml`, without the choices of scaling to zero and of the scaling method: a preview always scales to zero, on demand, as a schedule would run previews nobody opens. Change both together. `platform/root/diff.sh` can't render previews, which come from GitHub's list of pull requests, so `make lint` renders one, with the same checks as the environments in `envs/`.
- The label `preview` is written in `previews.yaml` and in the workflow, and `make lint` checks that both name the same one. Previews take the names `pr-<number>`, so `make lint` and `make env` refuse such a folder in `envs/`.
- The owner and repository the ApplicationSet lists pull requests from are annotations on Argo CD's cluster Secret, which `make platform` reads from `GIT_REPO_URL`. The ApplicationSet controller's webhook compares them with GitHub's names exactly, so a wrong capital makes it wait for its next check, `requeueAfterSeconds`. Tested on kind on 3 December 2026, against a public repository: the generated Applications, and their deletion when no pull request matched any more.
- A preview's namespace has Argo CD's tracking annotation (`argocd.argoproj.io/tracking-id`), set through `managedNamespaceMetadata`. Without it, Argo CD never deletes a namespace it created with `CreateNamespace`, and every closed pull request left an empty `env-pr-<number>`. With it, the namespace is one of the Application's resources: it isn't pruned while the preview runs, and it's deleted with the preview. The value names the Application and the namespace, in the form Argo CD 3.5.8 accepts for a cluster-scoped resource, `<Application>:/Namespace:<namespace>/<namespace>`: change it if their names change. It relies on Argo CD's default tracking by annotation, which `platform/argocd` doesn't change. Tested on kind on 3 December 2026. The environments in `envs/` don't have it, so removing one still leaves its namespace.

## Order and timing constraints

- The system node group depends on the Cilium `helm_release` in `infra/eks/`. Keep that dependency: with no default networking add-ons, nodes stay NotReady until Cilium runs.
- Bump the Gateway API CRDs before Cilium: Cilium's operator enables its Gateway API support only if the CRDs exist when it starts.
- Argo CD syncs Cilium automatically, one node at a time (`maxUnavailable: 1`), and Cilium is the network of the whole cluster. Review Cilium changes carefully.
- Every Karpenter NodePool sets the startup taint `node.cilium.io/agent-not-ready` (`NoExecute`). Without it, pods can start before Cilium is ready on the node, and cold starts sometimes fail.
- A cold start that needs a new node takes about 60-90s. An environment from `platform/dev-envs/scale-to-zero/` gets the waiting page at once instead of waiting. A route without it is held for up to `interceptor.readinessTimeout` (`platform/keda-add-ons-http/values.yaml`). The route's timeout (`route.timeout` in `platform/dev-envs/interceptor-route.yaml`, or in `envs/<env>/values.yaml` for one environment) must be longer than that, and `make lint` checks it. Envoy's own default is 15s.
- Teardown (`infra/eks/teardown.sh`, run by `make destroy` before `tofu destroy`) deletes what OpenTofu's state doesn't know: Karpenter's nodes, the Gateway's load balancer, and the volumes behind PVCs. Argo CD's application controller stops first, so self-heal can't recreate what teardown deletes. EC2NodeClasses must go while Karpenter still runs, because it deletes the instance profiles it created only then. The script finds environments by the namespace label `on-demand-dev-envs/environment`, which the dev-envs ApplicationSet sets. The Gateway also accepts routes only from namespaces with that label.
- The KEDA HTTP add-on is beta: read its release notes before bumping it.

## Timings, comments and docs

- Each scaling timing is set once, in the folder of the component that uses it, with a comment that gives the value for real use. The values are short for the talk (about 60s), so that the audience sees scale-down. The README's "Timings" table lists them; update it when one changes.
- Storage doesn't scale to zero: PVCs keep billing at zero replicas. Don't claim otherwise in docs or comments.
- Comments explain why, not what, for someone reading the repo after the talk. Keep them short and in plain language, with no figures of speech.
- When a change affects a procedure, version or timing that the README describes, update the README in the same change.
- Keep commits small: one logical change each, never dozens of files in one commit.

## Done means

1. `make lint` passes.
2. For a change in `platform/`, `envs/` or an app's chart, the diff from `platform/root/diff.sh` shows changes only in the Applications you meant to change.
3. For a change to scaling, routing or Karpenter, run a full cycle on a cluster and report the timings. Start with the environment at zero, request its host, and watch the pods and nodes come up. Then stop the traffic and check that the pods go back to zero, and that the database and the node do too. Say which cluster you used. Karpenter and node removal can only be checked on EKS, where every command needs approval.
