# On-demand dev environments

Demo for KCD Suisse Romande (CERN, 10 December 2026) talk: Kubernetes dev environments that cost no compute while nobody uses them. They start when a request arrives and stop when traffic stops, instead of following a fixed schedule.

How it works:

1. A request reaches the Gateway. The KEDA HTTP add-on holds it instead of returning an error.
2. The app's frontend and backend start (from 0 to 1 pod), and its Postgres database wakes up.
3. If no node has room, Karpenter starts one.
4. When traffic stops, the pods, the database and the node go back to zero.

## Layout

```
infra/eks/            OpenTofu: everything on the AWS side (network, cluster, nodes, IAM)
  charts/             small chart OpenTofu uses to install the Gateway API CRDs
  teardown.sh         cleanup that make destroy runs before deleting the cluster
platform/             everything Argo CD deploys, one folder per component
  root/               the ApplicationSet that turns each folder into an Argo CD Application,
                      and diff.sh, which shows what a change would deploy
  argocd/             Argo CD itself, and bootstrap.sh, its first install
  gateway-api/        Gateway API CRDs (the resource types Cilium's Gateway uses)
  keda/               scales dev environments down to zero and back up
  keda-add-ons-http/  holds requests while an environment starts, and tells KEDA about them
  cloudnative-pg/     runs each environment's Postgres, and stops and restarts it
  kyverno/            policy engine
  postgres-hibernation/ stops and starts each environment's Postgres with its pods
  environment-status/ a Kyverno policy that records when each environment stopped,
                      for the waiting page
  gateway/            the Gateway every environment is reached through, and its certificate
  dev-envs/           the ApplicationSets that turn each folder in envs/, and each pull request
                      with the label preview, into a dev environment, and scale-to-zero/,
                      the KEDA resources that start and stop one
  eks/                components that only run on EKS
    cilium/           pod network and Gateway
    karpenter/        starts and removes nodes for dev environments
    dev-nodepool/     which nodes Karpenter may start, and when it removes them
    external-secrets/ copies secrets from SSM Parameter Store into the cluster
  dns/                components that need a domain, on EKS only
    cert-manager/     gets the wildcard certificate from Let's Encrypt
    cloudflare/       the Cloudflare API token and the Let's Encrypt issuers
    external-dns/     points *.<domain> at the Gateway's load balancer
  previews/           components for previews of pull requests, on EKS only
    previews-github-token/ the GitHub token Argo CD lists pull requests with
apps/                 the apps a dev environment can run, one folder each, with a chart/
  qna-board/          the demo app: a Q&A board for talks
    backend/          REST API in Go, which stores the questions in Postgres
    frontend/         one HTML page served by nginx, which passes /api to the backend
    chart/            one environment of it: frontend, backend, Postgres, the route and an
                      analytics CronJob
    scale-to-zero.yaml  which Service and Deployments scale to zero, and which entry points
                      and jobs start only some of them
demo/                 scripts for the stage: watch.sh (make watch), an environment's starts and
                      stops, timed; call-api.sh (make call-api), a call to its API from outside;
                      reset.sh (make demo-reset), the demo's starting state again
docs/                 how some parts work in more detail, such as the waiting page
envs/                 one folder per dev environment: the app it runs, whether it scales
                      to zero, and its values
.github/workflows/    the pull request check that comments with what Argo CD would deploy,
                      make lint on every pull request, and the builds of the demo app's images,
                      for releases and for previews of pull requests
.githooks/            the check make hooks runs before each commit
.claude/settings.json commands Claude Code refuses to run here
AGENTS.md             instructions for coding agents
Makefile              every command; run make help
versions.env          versions of the CLI tools and of what only OpenTofu installs
local.mk.example      your personal settings; copy it to local.mk
```

## Who installs what

| Tool | Installs | Why |
| --- | --- | --- |
| OpenTofu (`make up`) | AWS resources and EKS add-ons. Cilium and the Gateway API CRDs, once. | Nodes can't start without Cilium, so it must exist before Argo CD. |
| `make platform` | Argo CD, once. | Nothing can deploy Argo CD before it runs. |
| Argo CD | Everything in `platform/`, itself included, from Git. | |

After their first install, Argo CD also manages Cilium and the Gateway API CRDs. Change them in Git, like everything else.

## How Argo CD finds components

- Every folder under `platform/` that has an `app.yaml` becomes one Argo CD Application, named after the folder. Folders under `platform/eks/` are only deployed on EKS, folders under `platform/dns/` only on EKS with a domain (`DOMAIN` in `local.mk`), and folders under `platform/previews/` only on EKS with previews of pull requests (`PREVIEWS=true` in `local.mk`).
- `app.yaml` says what to deploy. Either a public Helm chart, with its values in `values.yaml` next to it:
  ```yaml
  chart: karpenter
  chartRepo: public.ecr.aws/karpenter
  chartVersion: 1.15.2
  namespace: kube-system
  ```
  Or no chart: the folder itself is deployed, as a Helm chart or with a `kustomization.yaml`.
- A component takes values only from its own folder, with one exception: the cluster's domain. A chart that needs it names the Helm value in its `app.yaml`, for example `domainParameter: domain` in `platform/gateway`, and gets the domain there when the cluster has one. `domainPrefix: argocd.` puts a name in front of it, as in `argocd.<domain>`. A public chart can also name a second values file with `domainValues`, which Argo CD reads only on a cluster with a domain.
- Argo CD reads Git, not your disk: a change reaches the cluster only after you push.
- The repository, branch, domain and whether there are previews are not in Git. `make platform` stores them in the cluster (Secret `argocd/in-cluster`). Run it again after changing one of them.

## Getting started

You need OpenTofu (version in `versions.env`), the AWS CLI, kubectl, Helm, and an AWS account where you can create a VPC, an EKS cluster and IAM roles. The cluster costs money from `make up` until `make destroy`.

1. `cp local.mk.example local.mk`, then set `AWS_PROFILE` in it.
2. `make state`: creates the S3 bucket for OpenTofu's state. Once per AWS account and region.
3. `make plan` to see what will be created, then `make up`.
4. `make kubeconfig`, then `export KUBECONFIG=$PWD/.kube/eks`.
5. `make platform`: installs Argo CD, which then deploys the rest.
6. While the repository is private, give Argo CD read access with a GitHub fine-grained token (this repository only, Contents: read-only):
   ```
   read -rs TOKEN
   kubectl -n argocd create secret generic repository \
     --from-literal=type=git \
     --from-literal=url=https://github.com/FalcovLabs/on-demand-dev-envs.git \
     --from-literal=username=git --from-literal=password="$TOKEN"
   kubectl -n argocd label secret repository argocd.argoproj.io/secret-type=repository
   unset TOKEN
   ```
7. `make argocd-ui`, then open http://localhost:8080. It prints the admin password.

### A domain for the environments (optional)

With a domain, every environment gets its own name, such as `alice.dev.example.com`, with a Let's Encrypt certificate. The domain must be in a zone at Cloudflare; it can be a subdomain of the zone.

1. In Cloudflare, create an API token with two permissions, Zone:Read and DNS:Edit, for that zone only.
2. Store it in SSM Parameter Store under the cluster's name (`on-demand-dev-envs` unless you changed `CLUSTER_NAME`). External Secrets copies it into the cluster from there, so it is never in Git or in OpenTofu's state:
   ```
   read -rs TOKEN
   aws ssm put-parameter --region eu-central-1 --type SecureString \
     --name /on-demand-dev-envs/cloudflare-api-token --value "$TOKEN"
   unset TOKEN
   ```
3. Set `DOMAIN` in `local.mk`, then run `make platform` again. Argo CD then deploys `platform/dns/`.

### Argo CD on your domain, with GitHub login (optional)

With a domain, Argo CD's UI is also on `https://argocd.<domain>`, and the admin account from `make argocd-ui` works there. To log in with GitHub instead, for the members of one GitHub team only:

1. In your GitHub organization, create the team, or pick one. Note the organization's name and the team's slug as they appear in the team's URL, `github.com/orgs/<organization>/teams/<team>`: Dex compares both exactly, capitals included.
2. In the organization's settings, under Developer settings, register an OAuth App with:
   - Homepage URL: `https://argocd.<domain>`
   - Authorization callback URL: `https://argocd.<domain>/api/dex/callback`

   Then generate a client secret.
3. If the organization restricts access by OAuth Apps, approve this one in its settings (Third-party access). Otherwise Dex can't see who is in the team, and refuses everyone.
4. Store the four values in SSM Parameter Store, next to the Cloudflare token:
   ```
   aws ssm put-parameter --region eu-central-1 --type String \
     --name /on-demand-dev-envs/argocd-github-org --value <organization>
   aws ssm put-parameter --region eu-central-1 --type String \
     --name /on-demand-dev-envs/argocd-github-team --value <team>
   aws ssm put-parameter --region eu-central-1 --type String \
     --name /on-demand-dev-envs/argocd-github-client-id --value <client ID>
   read -rs SECRET
   aws ssm put-parameter --region eu-central-1 --type SecureString \
     --name /on-demand-dev-envs/argocd-github-client-secret --value "$SECRET"
   unset SECRET
   ```
5. External Secrets copies them into the Secret `argocd/argocd-github`. `kubectl -n argocd get externalsecret argocd-github` shows when it has. Then use "Log in via GitHub" on `https://argocd.<domain>`, or `argocd login argocd.<domain> --sso --grpc-web` from the CLI.

Every member of the team gets full access to Argo CD, like the admin account. Anyone else is refused by Dex, before reaching Argo CD.

### Deploy each push at once (optional)

Argo CD looks for new commits about every 3 minutes. With a domain, GitHub can tell it about each push instead, so a merge on the branch the cluster deploys is applied within seconds. Argo CD keeps polling, so a webhook that fails only delays a change. You need admin rights on the repository that Argo CD deploys.

1. Generate a secret, which GitHub signs each webhook with, and store it in SSM Parameter Store, next to the Cloudflare token:
   ```
   SECRET=$(openssl rand -hex 32)
   aws ssm put-parameter --region eu-central-1 --type SecureString \
     --name /on-demand-dev-envs/argocd-github-webhook-secret --value "$SECRET"
   unset SECRET
   ```
2. External Secrets copies it into the Secret `argocd/argocd-github-webhook`. `kubectl -n argocd get externalsecret argocd-github-webhook` shows when it has. argocd-server then reads it at once. The ApplicationSet controller reads it only when it starts, so restart it:
   ```
   kubectl -n argocd rollout restart deployment argocd-applicationset-controller
   ```
3. Create two webhooks on the repository, both for push events only. One goes to argocd-server, which refreshes the Applications. The other goes to the ApplicationSet controller, which creates the Applications of new folders in `platform/` and `envs/`. With the GitHub CLI, in your clone, which fills in `{owner}/{repo}`:
   ```
   SECRET=$(aws ssm get-parameter --region eu-central-1 --with-decryption \
     --name /on-demand-dev-envs/argocd-github-webhook-secret --query Parameter.Value --output text)
   for path in webhook applicationset-webhook; do
     gh api 'repos/{owner}/{repo}/hooks' -f 'events[]=push' \
       -f "config[url]=https://argocd.<domain>/api/$path" \
       -f 'config[content_type]=json' -f "config[secret]=$SECRET"
   done
   unset SECRET
   ```
   Or in the repository's settings, under Webhooks: the same two URLs, content type `application/json`, the secret, and "Just the push event".
4. After your next push, each webhook's "Recent Deliveries", in the repository's settings, shows the push with response 200. Otherwise the response says why, for example when the secret doesn't match.

To change the secret: step 1 with `--overwrite` on `put-parameter`, step 2, then the new secret on both webhooks in the repository's settings.

### Previews of pull requests (optional)

Each open pull request with the label `preview` can get its own dev environment, `pr-<number>`, on `https://pr-<number>.<domain>`. It always scales to zero on demand, never on a schedule: it starts on the first request and stops when nobody uses it. A new commit on the pull request updates it. Removing the label, or closing or merging the pull request, deletes it, with its database and its namespace.

Only the images come from the pull request. `.github/workflows/qna-board-preview.yaml` builds both from the pull request's last commit and pushes them, tagged with that commit, then comments on the pull request. The ApplicationSet in `platform/dev-envs/previews.yaml` deploys them with the chart from the branch the cluster deploys, not from the pull request: a chart from a pull request could deploy anything in the cluster. A change to the chart shows in the pull request's Argo CD diff comment instead. A pull request from a fork gets no preview, because its workflow can't push images.

Previews run on EKS only, from a repository on GitHub. You need admin rights on the repository.

1. On GitHub, create a fine-grained token with access to this repository only, and one permission: Pull requests, read-only. Argo CD lists the pull requests with it. Store it in SSM Parameter Store, next to the Cloudflare token:
   ```
   read -rs TOKEN
   aws ssm put-parameter --region eu-central-1 --type SecureString \
     --name /on-demand-dev-envs/github-previews-token --value "$TOKEN"
   unset TOKEN
   ```
2. Set `PREVIEWS=true` in `local.mk`, then run `make platform`. Argo CD then deploys `platform/previews/`, and External Secrets copies the token into the Secret `argocd/github-previews`: `kubectl -n argocd get externalsecret github-previews` shows when it has. `make platform` reads the repository's owner and name from `GIT_REPO_URL`; write the owner as GitHub does, capitals included, or the ApplicationSet controller ignores the webhook of step 4.
3. Create the label on the repository:
   ```
   gh label create preview --description "Deploy a preview of this pull request"
   ```
4. With a domain and the webhooks of "Deploy each push at once", tell the ApplicationSet controller about pull requests too, so that a new label or commit reaches the cluster within seconds rather than at its next check, every 3 minutes. In the repository's settings, under Webhooks, edit the one that goes to `/api/applicationset-webhook`, and add the "Pull requests" event to "Pushes".
5. The workflow pushes the images to the same packages as the release images, which must be public (see "Publish the demo app's images" below).

Running `make platform` without `PREVIEWS=true` deletes every preview. Each preview keeps its database's volume, which bills even while the preview is stopped, until the pull request is closed.

## Everyday work

- Run `make lint` before you push. CI runs it on every pull request too. Besides formatting and validation, it checks that every version is exact, that the ApplicationSets keep the settings that stop them from deleting Applications, and that no file contains an AWS account ID or the domain in your `local.mk`.
- Run `make hooks` once in your clone. Git then checks each commit for AWS account IDs and your domain before it's made. Nothing checks for secrets such as API tokens: keep them out of files, as the commands above do with `read -rs`.
- A pull request that changes `platform/`, `envs/` or a chart in `apps/` gets a comment that shows what Argo CD would deploy once it's merged: the manifests of every Application, as a diff against the branch it merges into. It's rendered from Git without a cluster, so changes made by hand in the cluster don't show. To see it before you push:
  ```
  git worktree add /tmp/main origin/main
  platform/root/diff.sh /tmp/main . /tmp/argocd-diff
  ```
  The comment is then in `/tmp/argocd-diff/comment.md`, the whole diff in `full.diff`.
- After a push, Argo CD applies the change within seconds if the repository's webhooks are set up (see "Deploy each push at once" above), within about 3 minutes otherwise.
- To try a branch on the cluster: push it, then run `make platform` while it's checked out. After the merge: `git switch main`, `git pull`, `make platform`.
- To try a change with kubectl before you push it, first turn off automated sync on the Application that deploys it, in the Argo CD UI or with:
  ```
  kubectl -n argocd patch application <name> --type json -p '[{"op":"remove","path":"/spec/syncPolicy/automated"}]'
  ```
  The ApplicationSets leave that setting as you set it (`ignoreApplicationDifferences`), so it stays off. Argo CD then shows the Application as out of sync, and no longer undoes your change. When you're done, turn automated sync back on in the UI: Argo CD puts back what Git says. Argo CD deploys itself (the Application `argocd`) too: while its automated sync is on, it undoes a change to its own components, such as scaling the ApplicationSet controller down.

**Add a component:** create `platform/<name>/` (or `platform/eks/<name>/` if it only works on EKS, `platform/dns/<name>/` if it needs a domain) with an `app.yaml` and a `values.yaml`, pin the chart version, and push. The Application appears by itself.

**Add a dev environment:** `make env NAME=alice` writes `envs/alice/`; nothing changes in the cluster yet. Like a folder in `platform/`, it has an `app.yaml`, which says what to deploy (`app: qna-board`, the chart in `apps/qna-board/chart`), and a `values.yaml`, which changes that chart's values for this environment only. `APP=<app>` picks another app. Commit and push the folder: Argo CD then creates the Application `env-alice` in the namespace `env-alice`. The environment answers on `https://alice.<domain>`, or on `alice.localhost` without a domain. On EKS, its pods run on nodes that Karpenter starts. Whether it scales to zero depends on `scaleToZero` in its `app.yaml`, or on the platform's default: see below.

**How an environment scales to zero:** its `app.yaml` says `scaleToZero: enabled`, or says nothing while `scaleToZero.enabledByDefault` in `platform/dev-envs/values.yaml` is `true`. That boolean switches the whole platform between opt-in (`false`, the default: only environments that ask for it) and opt-out (`true`: every environment, except those with `scaleToZero: disabled`); [docs/scale_to_zero_rollout.md](docs/scale_to_zero_rollout.md) is the guide to going from one to the other. The environment's Application `env-alice` then has a second source, `platform/dev-envs/scale-to-zero` with `apps/<app>/scale-to-zero.yaml`, which names the Service that receives its requests and the Deployments that start and stop with them: an `InterceptorRoute` for the environment's host, a `ScaledObject` per Deployment, and a `ReferenceGrant` in `keda`. That is the scaling method `onDemand`; the other one, `cron`, is described below. It also adds `platform/dev-envs/interceptor-route.yaml` to the app's values, which sends its route through the KEDA HTTP add-on's interceptor. Its namespace and Application get the label `on-demand-dev-envs/scale-to-zero`, `enabled` or `disabled`. An environment that doesn't scale to zero gets none of these resources. While the environment starts, the interceptor answers each request at once with a waiting page (`platform/dev-envs/scale-to-zero/files/waiting-page.html`), which opens the app as soon as the frontend is ready ([docs/waiting_page.md](docs/waiting_page.md)). It also says how long the environment was stopped, and estimates what that saved from what its pods request. A calculator on it compares always on, a schedule and on demand for a whole team. A Kyverno policy (`platform/environment-status`) records each stop in the ConfigMap `environment-status`, which the interceptor serves without waking the environment. Clients other than browsers, such as curl, get a 503 with a `Retry-After` header: `curl --fail --retry 30` waits for the app. Without `--fail`, curl also prints the body of each 503 it retries. These resources stay out of the app's chart, so the app knows nothing about KEDA. Postgres stops and starts with the pods: a Kyverno policy (`platform/postgres-hibernation`) sets the annotation `cnpg.io/hibernation` on the environment's CloudNativePG `Cluster`, `on` when none of its Deployments has a pod and `off` otherwise. It runs on each change KEDA makes to the Deployments, so the database follows the same signal and the same `cooldownPeriod`, with no timer of its own, and once it stops, its pod no longer keeps the Karpenter node running. Its volume stays, and keeps costing money while the environment is stopped. To keep an environment running all the time, set `scaleToZero: disabled` in its `app.yaml` and push: the next sync moves its route back to the frontend and prunes its KEDA resources, and the Deployments get their pod back.

**On demand or on a schedule:** `scalingMethod` in the environment's `app.yaml` says what starts and stops an environment that scales to zero. `onDemand`: requests, as above. `cron`: a schedule, with KEDA's cron trigger (`cron` in `platform/dev-envs/scale-to-zero/values.yaml`: Monday to Friday, 8:00 to 18:00, Zurich time). Without the line, `scaleToZero.defaultMethod` in `platform/dev-envs/values.yaml` decides, and it says `onDemand`. With `cron`, the environment's only KEDA resources are its `ScaledObject`s: its route goes straight to the frontend, there is no waiting page, and a request outside the schedule gets an error from the Gateway and starts nothing. Postgres hibernates outside the schedule too. The environment runs through the whole schedule even when nobody uses it: `make idle NAME=demo` shows how long it has been running, and when it last got a request. [docs/scale_to_zero_rollout.md](docs/scale_to_zero_rollout.md) describes the switch from one to the other.

**Jobs that need part of an environment:** the demo app's chart has a CronJob, `qna-board-analytics`, which counts the questions every night at 2:00 (`analytics` in `apps/qna-board/chart/values.yaml`). It calls the backend directly, not through the frontend, so the interceptor never sees it, and it usually finds the environment at zero. `jobs` in `apps/qna-board/scale-to-zero.yaml` gives the backend's `ScaledObject` a second trigger, KEDA's `kubernetes-workload`, which counts the job's pods. While one exists, Pending or Running, the backend runs, and Postgres with it, through the same Kyverno policy; the frontend stays at zero. This works with both scaling methods. The job knows nothing about KEDA: an init container retries the backend's `/api/ready` until it answers, which it does only once Postgres does. The backend stops `cooldownPeriod` after the job's pod ends; the finished pods the CronJob keeps don't count. KEDA checks the pod count every 15 seconds, so the backend can start up to that much after the job's pod. On EKS, the job's pod also waits for a node, and the backend shares it. A run that never ends would keep the backend and Postgres running, so Kubernetes stops it after `analytics.deadlineSeconds`. To run the job at once: `kubectl -n env-<name> create job --from=cronjob/qna-board-analytics <job name>`.

**Entry points that start part of an environment:** a client outside the cluster that needs only the backend's API, such as CI, can call `<env>-api.<domain>` instead of the environment's host. `entryPoints` in `apps/qna-board/scale-to-zero.yaml` gives that host an `InterceptorRoute` of its own, which sends its requests straight to the backend's Service, and gives the backend's `ScaledObject` a trigger on it. A request there starts the backend, and Postgres with it, but the frontend stays at zero. While the backend starts, the interceptor answers at once with a 503, `Retry-After: 5` and `{"status":"starting"}` instead of the waiting page, so `curl --fail --retry 30 https://<env>-api.<domain>/api/questions` waits for the API. `make call-api NAME=<env>` makes that call from your machine and prints each answer with its time; `make watch NAME=<env>` beside it shows the backend and Postgres start while the frontend stays at zero. Each entry point's host is `<env>-<name>.<domain>`, which the Gateway's wildcard certificate and DNS record already cover. The app's chart must answer on it too, as qna-board's does with `route.extraHosts`, and `make lint` checks that both charts name the same hosts. With `scalingMethod: cron`, there is no `InterceptorRoute`, and the API host reaches the frontend, which passes `/api` on, like the main host. An entry point is a host, not a path such as `/api`, because the page in the browser calls `/api` too, and those calls must keep the frontend running. Postgres starts with any of the environment's Deployments, so every entry point starts it.

**Watch an environment start and stop:** `make watch NAME=<env>` (`demo/watch.sh`) prints the environment's state, then a line for each change, with the time since the start or the stop began: KEDA's triggers, the Deployments' replica counts, Postgres's hibernation, the pods, and Karpenter's NodeClaims and nodes. A start ends with how long the environment took to be ready, or which Deployments stayed at zero when a job started only some of them. A stop ends once the pods are gone and Postgres has hibernated. It only reads the cluster and sends no request, so it never starts the environment itself: open the environment in a browser to see a cold start. It reads the cluster about every second, so each time is right to about a second. The nodes are all of Karpenter's, whichever environment runs on them.

**Reset the demo between rehearsals:** `make demo-reset` (`demo/reset.sh`) puts back the state the talk starts from. It removes the label `preview` from every open pull request, so their previews are deleted, and opens a pull request on the branch the cluster deploys (`GIT_REVISION`) that sets `demo` to `scalingMethod: cron`, comments out `develop`'s `scalingMethod`, and sets `scaleToZero.defaultMethod: cron`. It doesn't merge that pull request, and it doesn't touch the cluster: once you merge it, Argo CD applies it, and the schedule starts both environments during its hours. It works in a temporary worktree, so your checkout stays as it is. It needs the GitHub CLI, logged in with the right to push and to edit pull requests. The pull requests merged on stage are yours to prepare.

**Add an app:** create `apps/<app>/chart/`, a Helm chart that takes two values from the ApplicationSet: `environment`, the environment's name, and `host`, the name it answers on. It must route that host through the Gateway in `platform/gateway` itself, as `apps/qna-board/chart/templates/httproute.yaml` does. For its environments to scale to zero, the chart also takes `route.backend` (`name`, `namespace`, `port`) and `route.timeout` for that route, which `platform/dev-envs/interceptor-route.yaml` sets, and the app has an `apps/<app>/scale-to-zero.yaml` like qna-board's. A job that calls some of its Deployments without going through the route goes under `jobs` in that file, and a host that starts only some of them under `entryPoints`, as described above. Without it, its environments must say `scaleToZero: disabled`; `make lint` checks it. Then `make env NAME=<env> APP=<app>`.

**Preview a pull request:** with previews set up (see "Previews of pull requests" above), add the label `preview` to a pull request from a branch of this repository. Once its images are pushed, a comment on the pull request says so, and the preview answers on `https://pr-<number>.<domain>`, behind the waiting page while it starts. While a preview runs, a new commit can reach it before its images are pushed: the new pod waits for them, and the old one keeps answering. Remove the label, or close the pull request, to delete the preview, namespace included: unlike a dev environment from `envs/`, it needs no deletion by hand in Argo CD. Previews take the names `pr-<number>`, so `make env` and `make lint` refuse them in `envs/`.

**Remove a dev environment:** as for a component, delete `envs/<name>/` and push, then delete the Application `env-<name>` in the Argo CD UI with a cascading propagation policy. Argo CD deletes everything it deployed, the database and its volume included, and the namespace `env-<name>`: the ApplicationSet gives it Argo CD's tracking annotation, which makes it one of the Application's resources. A namespace left by an environment removed before the annotation existed stays until you delete it: `kubectl delete namespace env-<name>`.

**Publish the demo app's images:** a pull request that changes `apps/qna-board/` builds both images for `linux/amd64` and `linux/arm64`, without pushing them. A pull request with the label `preview` pushes them too, tagged with its last commit, for its preview. Once it's merged, push a tag:
```
git tag qna-board-v1.0.0
git push origin qna-board-v1.0.0
```
The workflow then pushes `ghcr.io/<owner>/qna-board-backend:1.0.0` and `ghcr.io/<owner>/qna-board-frontend:1.0.0`, where `<owner>` is the repository's owner. GitHub makes a new package private: after the first push, set both packages to public in their package settings, so clusters can pull them without credentials. Then set `appVersion` in `apps/qna-board/chart/Chart.yaml` to the new version and push: every environment deploys it.

**Remove a component** (not tested yet):

1. Delete its folder and push. The Application stays, but it isn't updated anymore.
2. In the Argo CD UI, delete the Application with a cascading propagation policy (Foreground or Background). Argo CD then deletes everything it deployed.

Keep this order: if the folder still exists, the ApplicationSet creates the Application again and everything comes back.

## Where versions live

| What | Where |
| --- | --- |
| OpenTofu, Kubernetes, EKS add-ons, node AMI | `versions.env` |
| Charts Argo CD deploys (Argo CD, Cilium, Karpenter, KEDA, the KEDA HTTP add-on, CloudNativePG, Kyverno, External Secrets, cert-manager, ExternalDNS) | `app.yaml` of their folder |
| Helm and kustomize for the pull request diff (the versions Argo CD bundles) | `versions.env` |
| Gateway API | the release URL in `platform/gateway-api/kustomization.yaml` |
| OpenTofu providers and modules | the `.tf` files in `infra/eks/` |
| Base images of the demo app | the `Dockerfile`s in `apps/qna-board/` |
| The demo app's images that environments run | `appVersion` in `apps/qna-board/chart/Chart.yaml` |
| Postgres of the dev environments, and the analytics job's image | `apps/qna-board/chart/values.yaml` |

Argo CD can't read `versions.env`, so the cluster name and the AMI version are written again in `platform/eks/`. `make lint` checks that they still match.

## Timings

The scaling timings are set for the talk, so the audience sees an environment stop within a couple of minutes. For real use, take the longer values:

| What | Where | Talk | Real use |
| --- | --- | --- | --- |
| How long pods keep running after the last request (KEDA `cooldownPeriod`) | `platform/dev-envs/scale-to-zero/values.yaml` | 60s | 600s |
| How long the interceptor counts requests for KEDA (`requestRateWindow`). Pods stop once a whole window has passed with no request, and `cooldownPeriod` after that | `platform/dev-envs/scale-to-zero/values.yaml` | 1m | 1m |
| When environments with `scalingMethod: cron` run (`cron`), in the time zone it names | `platform/dev-envs/scale-to-zero/values.yaml` | Monday to Friday, 8:00 to 18:00 | your working hours |
| How long an empty node stays before Karpenter removes it (`consolidateAfter`) | `platform/eks/dev-nodepool/nodepool.yaml` | 60s | 5m |
| How long the interceptor holds a request while an environment starts (`interceptor.readinessTimeout`). Environments with a waiting page get it at once instead | `platform/keda-add-ons-http/values.yaml` | 120s | 120s |
| The route's request timeout, which must be longer than the interceptor's; `make lint` checks it | `platform/dev-envs/interceptor-route.yaml`; `envs/<env>/values.yaml` can change it for one environment | 150s | 150s |

## Be careful

- **Cilium is the network of the whole cluster.** Argo CD applies Cilium changes by itself, one node at a time, so review them closely.
- **Don't touch the `cilium` and `gateway-api-crds` Helm releases.** They describe the first install, not what runs now. Never run `helm upgrade`, `rollback` or `uninstall` on them, and don't delete them.
- **Keep the two `syncPolicy` settings at the top of `platform/root/applicationset.yaml`.** They stop the ApplicationSet from deleting Applications and their workloads.
- **The previews ApplicationSet deletes previews, databases included.** It is the only one that deletes Applications: when a pull request loses its label or is closed, and when `make platform` runs without `PREVIEWS=true`. Keep it to previews only, in `platform/dev-envs/previews.yaml`.
- **An environment can start with its Postgres still hibernated.** If CloudNativePG's operator or Kyverno's admission controller is down at the moment KEDA starts or stops an environment, the hibernation annotation doesn't change, and Kyverno stops retrying after a few seconds. Postgres keeps its state until the next start or stop, so after a missed start, `/api` fails until traffic stops for the cooldown and comes back. To wake it by hand: `kubectl annotate cluster qna-board-db -n env-<name> --overwrite cnpg.io/hibernation=off`.
- **If Argo CD itself breaks,** it can't repair itself from Git. The top of `platform/argocd/bootstrap.sh` explains how to reinstall it.

## Tear down

`make destroy` deletes the dev environments, previews included, the nodes Karpenter started, the load balancers and the volumes, and then the cluster. With a domain, it also waits until ExternalDNS has deleted the `*.<domain>` record. The S3 state bucket and the Cloudflare token in SSM stay. It hasn't been tested end to end yet.

## To do

- **More on the waiting page.** It doesn't yet say which step of the start is under way (node, database, backend, frontend), or what stopping has really saved over a month. Content on energy is to come too.
- **`make local-up`**, to run the platform on a kind cluster, without AWS.
- **Control who may opt out.** In opt-out mode, staying on all the time should need someone's approval: a Kyverno policy on the namespace label `on-demand-dev-envs/scale-to-zero=disabled`, or a review rule on `scaleToZero: disabled` in `envs/`.
- **Tests not run yet:** `make destroy` end to end, and removing a component or a dev environment.
