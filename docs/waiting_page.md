# The waiting page

A dev environment that scales to zero takes time to start again: a few seconds when a node has room, and one to two minutes when Karpenter must start a node and Postgres must wake up first. Without a waiting page, the browser shows a blank tab for all that time. With it, the visitor sees at once that the environment is starting, and the app opens by itself when it is ready.

The page adds no pod. The KEDA HTTP add-on's interceptor serves it. The interceptor already receives every request to a dev environment and runs on the system nodes, so the page can't keep a Karpenter node running, and costs nothing while nobody visits.

## The parts

```mermaid
flowchart LR
  browser["Browser, curl or CI job"] --> nlb["Network Load Balancer"]
  nlb --> gw["Gateway dev-envs<br/>(Cilium)"]
  gw -->|"HTTPRoute of env-NAME"| icp

  subgraph keda ["namespace keda, on the system nodes"]
    icp["Interceptor<br/>2 replicas"]
    scaler["External scaler"]
    op["KEDA operator"]
  end

  subgraph kyv ["namespace kyverno, on the system nodes"]
    pol["Kyverno<br/>policy environment-status"]
  end

  subgraph env ["namespace env-NAME, on Karpenter nodes"]
    cm[("ConfigMap<br/>waiting-page")]
    st[("ConfigMap<br/>environment-status")]
    ir["InterceptorRoute"]
    so["ScaledObjects<br/>frontend and backend"]
    fe["frontend<br/>(nginx)"]
    be["backend"]
    db[("Postgres")]
  end

  icp -. "reads" .-> ir
  icp -. "no ready pod: serves" .-> cm
  icp -. "/_environment/: serves" .-> st
  icp -->|"a pod is ready: passes on"| fe
  fe -->|"/api"| be --> db
  icp -. "request counts" .-> scaler -. "active or not" .-> op
  op -. "0 or 1 replica" .-> so
  so -.-> fe
  so -.-> be
  op -. "scales to 0" .-> pol -. "writes the stop" .-> st
```

The `ConfigMap`s and the `InterceptorRoute` are only read by the interceptor. They don't run anything, so the namespace's Karpenter node can still be removed while the environment is at zero.

## How a visit goes

```mermaid
sequenceDiagram
  autonumber
  participant B as Browser
  participant I as Interceptor
  participant K as KEDA
  participant N as Karpenter
  participant F as Frontend pod

  B->>I: GET /
  Note over I: counts the request
  I-->>B: 503 waiting page, X-Environment-Waking: true
  B->>I: GET /_environment/status.json
  Note over I: not counted
  I-->>B: 200, the last stop: when, and what the pods requested
  I->>K: requests in the last minute > 0
  K->>F: scale frontend and backend 0 to 1
  opt no node has room
    N->>N: start a node (about 50s)
  end
  loop every 2s until the app answers
    B->>I: GET / (from the page's script)
    I-->>B: 503 waiting page
  end
  Note over F: ready once nginx reaches a ready backend,<br/>which is ready once Postgres answers
  B->>I: GET /
  I->>F: passes the request on
  F-->>B: 200, no X-Environment-Waking header
  Note over B: the page reloads: the visitor has the app
```

1. The browser asks for `https://<env>.<domain>/`. The `HTTPRoute` sends every request for that host to the interceptor.
2. The interceptor counts the request. This count is what tells KEDA to start the environment.
3. It then checks whether the frontend Service has a ready pod.
   - **No ready pod:** it answers at once with the waiting page, status `503`, and the header `X-Environment-Waking: true`.
   - **A ready pod:** it passes the request on to the frontend, as for any request.
4. The page asks for `/_environment/status.json`, which the interceptor answers itself without counting the request, and shows how long the environment was stopped and what that saved (see below).
5. Every 2 seconds, the page asks for the same address again. Each of these requests is counted too, so the environment keeps starting while someone waits.
6. Once a response comes back with status 200 and without `X-Environment-Waking`, the response is the app's own, and the page reloads.

The frontend is ready only once nginx reaches a ready backend, and the backend is ready only while Postgres answers. So the page goes away only once the whole environment works, database included.

## What the interceptor decides for each request

```mermaid
flowchart TD
  req["Request for env-NAME's host"] --> static{"Path starts with<br/>/_environment/?"}
  static -->|yes| status["Answer with status.json<br/>from environment-status,<br/>not counted"]
  static -->|no| count["Count it, for the scaler"]
  count --> ready{"Frontend Service has<br/>a ready pod?"}
  ready -->|yes| proxy["Pass it on to the frontend"]
  ready -->|no| page["Answer with the waiting page:<br/>503, Retry-After: 5,<br/>X-Environment-Waking: true"]
```

The first branch is `staticRoutes`, the other `coldStart.placeholder`, both on the `InterceptorRoute` (HTTP add-on 0.16). Without it, the interceptor would hold the request until the frontend is ready, for up to `interceptor.readinessTimeout` (120s), and the browser would show nothing meanwhile.

## The configuration

Almost everything is in `platform/dev-envs/scale-to-zero/`, the chart that makes an environment scale to zero. The app's chart knows nothing about it, and nothing changes in `envs/` or `apps/`: every environment that scales to zero gets the page ([scale_to_zero_rollout.md](scale_to_zero_rollout.md)).

| File | What it holds |
| --- | --- |
| `templates/interceptorroute.yaml` | The environment's `InterceptorRoute`: where requests go, the waiting page, the status route, and the metrics KEDA scales on |
| `templates/waiting-page.yaml` | The `ConfigMap` `waiting-page`, which holds the page |
| `templates/environment-status.yaml` | The `ConfigMap` `environment-status`, created with an empty `status.json`, which Kyverno fills at each stop |
| `files/waiting-page.html` | The page: HTML, CSS and a short script, with no external files |
| `values.yaml` | `requestRateWindow`, `cooldownPeriod`, and `waitingPage`: `slowAfterSeconds`, the prices and the calculator's settings |
| `platform/environment-status/` | The Kyverno policy that writes `status.json`, and a ClusterRole that lets it read ScaledObjects |
| `platform/dev-envs/applicationset.yaml` | adds the chart as a second source to the environment's Application, and `ignoreDifferences` on the data of `environment-status`, so self-heal doesn't empty it |

The `InterceptorRoute` for `envs/demo`, as Argo CD renders it:

```yaml
apiVersion: http.keda.sh/v1beta1
kind: InterceptorRoute
metadata:
  name: qna-board-frontend          # the Service from apps/qna-board/scale-to-zero.yaml
spec:
  target:
    service: qna-board-frontend
    port: 80
  rules:
    - hosts:
        - demo.<domain>             # set by the ApplicationSet
  coldStart:
    overflow: Reject                # the API server's default, written out for Argo CD
    placeholder:
      response:
        statusCode: 503
        headers:
          Content-Type: text/html; charset=utf-8
          Cache-Control: no-store
          Retry-After: "5"
          X-Environment-Waking: "true"   # the page reloads once a response lacks it
        bodyFromConfigMap:
          name: waiting-page
          key: index.html           # every path gets the page, /api/... included
  staticRoutes:                     # answered by the interceptor, never counted
    - rules:
        - paths:
            - value: /_environment/
      responseMode: Always          # even while the app is up
      response:
        statusCode: 200
        headers:
          Content-Type: application/json
          Cache-Control: no-store
        bodyFromConfigMap:
          name: environment-status
          key: status.json
  scalingMetric:
    concurrency:
      targetValue: 100
    requestRate:                    # see "Why the request rate" below
      targetValue: 100
      window: 1m                    # requestRateWindow
      granularity: 1s
```

Both `ConfigMap`s need the label `http.keda.sh/response-body: "true"`: the interceptor only reads ConfigMaps with it. Without it, or without the key the route names, the interceptor answers with a 500.

| Value | Where | Default | What it does |
| --- | --- | --- | --- |
| `requestRateWindow` | `platform/dev-envs/scale-to-zero/values.yaml` | `1m` | How long the interceptor counts requests for KEDA. The environment stays active until a whole window has passed with no request |
| `cooldownPeriod` | the same file | `60` (talk), `600` (real use) | Seconds the pods keep running once KEDA sees no request |
| `waitingPage.slowAfterSeconds` | the same file | `120` | After this long, the page says the start is taking longer than usual |
| `waitingPage.price` | the same file | USD 0.0156 per vCPU-hour, 0.00178 per GiB-hour | What the page multiplies the stopped pods' requests by. `basis` is the line shown under the estimate |
| `waitingPage.price.node` | the same file | 2 vCPU, 4 GiB, USD 0.0384 an hour | The node the calculator counts when each environment has one to itself |
| `waitingPage.price.exchangeRates` | the same file | EUR 0.899 per USD (ECB, 11 November 2026) | The other currencies the page offers. `ratesSource` is shown wherever it converts |
| `waitingPage.calculator.tailMinutes` | the same file | `11` | How long the calculator counts an environment as running after each session |
| `interceptor.readinessTimeout` | `platform/keda-add-ons-http/values.yaml` | `120s` | Only for routes without a waiting page: how long a request is held |

## Why the request rate

The scaler can measure two things for each `InterceptorRoute`. `concurrency` is the number of requests in progress, and the scaler reads it twice a second. `requestRate` is the number of requests over a window.

- A request held until the environment is ready stays in progress for seconds, so `concurrency` alone was enough before the waiting page.
- The waiting page is answered in about a millisecond, so the scaler would almost never see it in progress, and the environment would never start.
- `requestRate` counts every request, the ones answered with the page included. KEDA sees the environment as active while either value is above zero.

```mermaid
timeline
  title After the last request (talk timings)
  0s : last request
  about 70s : the 1-minute window holds no request any more : KEDA marks the environment inactive
  about 2 min : cooldownPeriod has passed : the pods are back at zero
```

The cost: an environment now stops about 2 minutes after its last request, instead of about 1 minute.

## What the page shows

- That the environment is waking up, and its name (the first part of the host name).
- How long the visitor has waited. A reload by hand doesn't reset the count: the page keeps the start time in the browser's session storage.
- How long the environment had been stopped, since when, and an estimate of what that saved. For example: stopped for 3 h 12 min, 0.56 vCPU·h and 1.1 GiB·h of memory not reserved meanwhile, about $0.011.
- After `waitingPage.slowAfterSeconds`, a message that the start is taking longer than usual, and to contact the platform team if it goes on.
- A calculator that compares three ways to run a team's environments: always on, on a schedule, and on demand. See "The calculator" below.

It shows nothing that it can't know: no progress bar, and no promise of when the app will be ready.

Once the visitor has changed anything in the calculator, the page no longer reloads by itself when the app is ready, so that it doesn't take the page away from under them. It says the app is ready instead, with a button to open it.

## The calculator

The visitor sets how many environments a team has, how many of them are used on a working day, for how many hours and in how many sessions, and the hours of a schedule. The page shows what each model would use over a day, a month or a year, in US dollars, euros, vCPU-hours or GiB-hours, and what on demand saves compared with the other two. When the inputs make on demand cost more than the schedule, the headline says so.

Hours each environment runs in a week:

```
always on    = 24 × 7
on schedule  = hours of the schedule × working days
on demand    = min(24, hours used + sessions × tailMinutes / 60) × working days × share used
```

- `tailMinutes` is how long an environment keeps running after its last request: 11 minutes, from the real-use timings (a 1-minute request window and a 600 s cooldown), not the talk's. With the talk's timings, on demand would look cheaper than it is.
- Each hour costs either a whole node (`price.node`: the t4g.medium, 2 vCPU and 4 GiB), when each environment has one to itself and Karpenter removes it at the stop, or what this environment's pods request, when environments share nodes. Pod requests come from `status.json`, so that choice is off until the environment has stopped once.
- A day is an average day of the week, a month is 4.35 weeks.
- Other currencies come from `price.exchangeRates`, set by hand, because the page loads nothing from outside the cluster. The currency chosen applies to the whole page, the saving on the status card included, and the page names the rate and `ratesSource` wherever it converts.
- Storage keeps billing in every model, so the calculator leaves it out.

## How long it was stopped, and what that saved

The page can't read the cluster, and when it loads, the cluster no longer knows when the environment stopped: KEDA's `lastActiveTime` changes about a second after the first request. So the stop is written down when it happens.

```mermaid
sequenceDiagram
  autonumber
  participant K as KEDA
  participant A as Kubernetes API
  participant P as Kyverno<br/>policy environment-status
  participant C as ConfigMap<br/>environment-status
  participant I as Interceptor

  Note over K: cooldownPeriod after the last request
  K->>A: scale frontend and backend to 0
  A->>P: the change (admission webhook)
  Note over P: once no Deployment has a pod, reads the<br/>ScaledObjects, Deployments and Postgres Cluster
  P->>C: status.json: when it stopped,<br/>what each pod requested
  Note over C: hours or days later
  I->>C: reads status.json for /_environment/status.json
```

The policy runs on the same changes as Postgres hibernation (`platform/postgres-hibernation`): KEDA scaling the environment's Deployments. When none of them has a pod any more, it writes:

```json
{
  "lastActiveAt": "2026-11-28T15:07:42Z",
  "stoppedAt": "2026-11-28T15:08:42Z",
  "pods": [
    {"name": "qna-board-backend", "pods": 1, "cpu": ["50m"], "memory": ["64Mi"]},
    {"name": "qna-board-frontend", "pods": 1, "cpu": ["25m"], "memory": ["32Mi"]},
    {"name": "qna-board-db", "pods": 1, "cpu": ["100m"], "memory": ["256Mi"]}
  ]
}
```

- `lastActiveAt` is the ScaledObjects' `lastActiveTime`, and `stoppedAt` adds their `cooldownPeriod`: when KEDA scaled to zero. It is computed, not read from a clock, so every later change made while the environment is stopped gives the same status, and the policy skips the write.
- `pods` lists what each container requests, as the Deployments and the Postgres `Cluster` write it. Postgres is listed only when its `Cluster` has the annotation `cnpg.io/hibernation`, that is, when it hibernates. Otherwise it keeps running, and its stop saves nothing.
- A start leaves the status as it is: the page reads it during the start.

The page then works out, from the time the visitor arrived:

```
hours stopped = arrival - stoppedAt
saved         = hours stopped × (vCPU requested × perVcpuHour + GiB requested × perGiBHour)
```

The prices in `values.yaml` come from the on-demand price of a t4g.medium in eu-central-1, the cheapest instance the dev NodePool allows, split between CPU and memory in the ratio of a c7g.large and an m7g.large, which differ only in memory. Change them with the NodePool or the region.

This is an estimate of what the pods reserved, not an AWS bill:

- When the environment was alone on its node, Karpenter removed the whole node, which saves more than the pods' requests.
- Storage keeps billing: the Postgres volume stays while the environment is stopped.
- The page shows nothing when the status is empty (no stop since the policy was installed), or when the stop is less than a minute old.

## Clients other than browsers

The interceptor treats every request the same, so `curl`, a CI job or an agent also get the waiting page, with status `503` and `Retry-After: 5`, instead of waiting for the app. Ask them to retry:

```
curl --fail --retry 30 https://<env>.<domain>/api/questions
```

curl retries on a 503, and waits as long as `Retry-After` says. Without `--fail`, it also prints the body of each 503 it retries, here the waiting page, before the app's answer.

A client that needs only the backend's API can call its entry point instead, `<env>-api.<domain>`, which starts the backend and Postgres but not the frontend (README, "Entry points that start part of an environment"). While the backend starts, that host answers with the same status and `Retry-After`, with `{"status":"starting"}` as the body instead of the page.

## Simulating a slower start

When a node already has room, an environment starts in a few seconds, and the page is gone before anyone can look at it. The qna-board chart can make every start slower on purpose, to show what a start that waits for a node looks like.

`frontend.startupDelaySeconds` adds an init container to the frontend's pod that runs `sleep` for that many seconds. The frontend container starts only after it, so the frontend isn't ready, and the interceptor keeps serving the page, for at least that long:

```mermaid
gantt
  title Start with startupDelaySeconds 60, on a node with room
  dateFormat ss
  axisFormat %Ss
  section Backend
    start, connect to Postgres :b, 00, 5s
  section Frontend pod
    init container sleep 60 :i, 00, 60s
    nginx starts, ready probe passes :f, after i, 3s
  section Visitor
    waiting page :w, 00, 63s
    app :after w, 5s
```

It is 0 by default, which adds nothing. Set it in an environment's `values.yaml`:

```yaml
frontend:
  startupDelaySeconds: 60
```

`envs/demo` sets 0. Set 60 there to see the page on every start: it is about as long as a start that needs a new node. The init container uses the frontend's own image, so it adds no image to pull, and requests 1m of CPU and 8Mi of memory.

The delay runs at the same time as the rest of the start, not after it. On a start that needs a new node and wakes Postgres, the backend alone took 91s, so a 60s delay added about 34s there: the app was ready after 125s, past `waitingPage.slowAfterSeconds` (120s).

To try another value without pushing, turn off automated sync on `env-<name>` (see the README), render the Deployment, and apply it:

```
helm template qna-board apps/qna-board/chart -n env-<name> -f envs/<name>/values.yaml \
  --set environment=<name>,host=<name>.<domain> --set frontend.startupDelaySeconds=90 \
  --show-only templates/frontend.yaml > /tmp/frontend.yaml
```

The file holds the Deployment and the Service. Apply both under Argo CD's field manager, so Argo CD takes the fields back when automated sync is on again:

```
kubectl apply -n env-<name> --server-side --field-manager=argocd-controller --force-conflicts -f /tmp/frontend.yaml
```

The Deployment has no `replicas` field, so the count KEDA sets stays.

## Measured

On EKS, on 25 November 2026:

| Start | First answer (waiting page) | App ready | Back to zero after the last request |
| --- | --- | --- | --- |
| A node had room, Postgres running | under 1s | 5s | 112s |
| No node, Postgres hibernated (by hand: hibernation isn't in Git yet) | under 1s | 91s for the backend: 49s for the node, then Postgres and the backend | not measured |

## Changing the page

Edit `files/waiting-page.html` and push. Argo CD updates the `ConfigMap` in every environment, and the interceptor serves the new page without a restart. Helm renders the file with `tpl`, so the page can use values from `values.yaml`. So don't write two opening braces in it, except for a Helm value.

To see the page without a cluster, open the HTML file in a browser. The waiting time and the reload only work when the interceptor serves it.

To try a change on a cluster before pushing it, follow "To try a change with kubectl" in the README. `helm template` writes no namespace, so pass `-n env-<name>` to `kubectl apply`.

## When something goes wrong

| What you see | Why |
| --- | --- |
| A 500 instead of the page | The `ConfigMap` is missing, lacks the label `http.keda.sh/response-body: "true"`, or lacks the key `index.html` |
| The page stays up and the environment never starts | The `InterceptorRoute` has no `requestRate`. Check `kubectl -n env-<name> get scaledobject`: `ACTIVE` should turn `True` after the first request |
| The environment never goes back to zero | Something still sends requests: an open tab of the app or of the waiting page, a health check, or a CI job |
| "Taking longer than usual" on every cold start | A start that needs a node and Postgres takes 1.5 to 2 minutes. Raise `waitingPage.slowAfterSeconds` |
| The page doesn't say how long the environment was stopped | Check `kubectl -n env-<name> get configmap environment-status -o yaml`. `{}` means no stop since the policy was installed. If it stays `{}` after a stop, check that the `environment-status` Application is synced, and the Kyverno background controller's logs |
| The stop is written, then emptied again | The Application `env-<name>` lacks the `ignoreDifferences` on `environment-status` from the ApplicationSet, so self-heal undoes it |

## Not done yet

- Which step of the start is under way (node, database, backend, frontend). The same pattern would work: a policy writes the step in `environment-status`, and the page reads it every few seconds.
- What stopping has really saved over a month, rather than the calculator's model, and what it means in energy. Kubernetes events can't be used for a history: EKS keeps them for about an hour.
