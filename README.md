# k3s-production-stack

A Node.js app, its MongoDB, and the Kubernetes objects that run them, packaged
as a Helm chart and delivered to a real k3s cluster by ArgoCD. Prometheus runs
next to them and scrapes the app's own metrics. The cluster is created and
destroyed inside a GitHub Actions run. This is the third rung of a
DevOps ladder: the app image is built by the pipeline in
[ahmed-default/NodeJS_App](https://github.com/ahmed-default/NodeJS_App) and
pulled from `ghcr.io/ahmed-default/nodejs_app`.

The first version of this repo was plain YAML applied with `kubectl apply`. It
then became one chart with two environments, and the manifests in `k8s/` are
gone: git history holds them if you want to see the before picture. The chart is
now deployed by ArgoCD reading this repository, not by a CI step.

## The chart

```
charts/solar-system/
  Chart.yaml                     chart metadata (version 0.4.0)
  values.yaml                    every knob, with development-safe defaults
  values-dev.yaml                1 replica, small requests, host dev.solar.local
  values-prod.yaml               3 replicas, real headroom, host solar.local
  values-ci.yaml                 3 replicas: the shape the drain test drains
  templates/
    _helpers.tpl                 names, common labels, per-component selector labels
    namespace.yaml               the namespace itself (optional, see below)
    deployment.yaml              app Deployment: init container, env, probes,
                                 and the annotation that asks to be scraped
    service.yaml                 ClusterIP Service, port 80 -> container port 3000
    ingress.yaml                 Traefik Ingress for the configured host
    mongo.yaml                   MongoDB 4.4 Deployment + ClusterIP Service
    pdb.yaml                     PodDisruptionBudget for the app
    networkpolicy.yaml           default deny, plus the four flows that are allowed
```

Fourteen objects come out of a render: the Namespace, the app Deployment, the
app Service, the Ingress, the mongo Deployment, the mongo Service, the app's
PodDisruptionBudget and seven NetworkPolicies.

What a template may not hardcode lives in `values.yaml`: image repository and
tag, replica count, resource requests and limits, both probe paths and all of
their timings, the ingress host, and the mongo image, database name and storage
size. Changing an environment is a values file, not an edit to a template.

One thing is deliberately not a value: the database password. It comes from a
Secret, never from this file, and the section on secrets below says where that
Secret comes from.

The two environment files differ in things that change how the stack behaves,
not just in cosmetics: replica count (1 vs 3), app and mongo resources, mongo
storage size, the ingress host, so a dev install cannot answer a request meant
for production, and the disruption budget (`minAvailable` 1 vs 2).

`values-ci.yaml` is not a third environment. It exists for one test: three
replicas with `minAvailable 2` is the only shape in which the Eviction API will
move an app pod, and the drain proof needs that shape to exist in Git rather
than be created by the job. The second Application deploys it into
`solar-system-ci`, a namespace nothing else uses.

### Names of the objects

The release is named `solar-system`, so the app objects are `solar-system` and
the database objects are `solar-system-mongo`. Selector labels carry an
`app.kubernetes.io/component` value, so the two Deployments can never select
each other's pods.

ArgoCD sets the Helm release name explicitly (`helm.releaseName` in the
Application) instead of letting it default, because every object name in the
chart is derived from that value.

### The namespace belongs to the chart now

`namespace.create` is `true`, so the chart renders the Namespace object, and
ArgoCD applies it like any other object: the namespace is described in Git with
everything else. The Application also sets `CreateNamespace=true`, which creates
the destination namespace before the first sync so there is somewhere to write
before that object lands.

The one place the chart's copy is still switched off is a manual
`helm install --create-namespace`, where Helm creates the namespace outside the
release and refuses to adopt a second copy of it (`Namespace "solar-system"
exists and cannot be imported into the current release`). CI no longer uses that
path; see below.

## How a deploy happens: ArgoCD

`argocd/` holds three objects and no manifests:

```
argocd/project.yaml        the AppProject: this repository, the two namespaces
                           this repo owns, one cluster-scoped kind (the
                           Namespace the chart renders)
argocd/application.yaml    the dev Application: repo, path, revision, values
                           file, destination, and the sync policy
argocd/application-ci.yaml the drain test's Application: same chart, same
                           project, values-ci.yaml, namespace solar-system-ci
```

The Application points at this repository, path `charts/solar-system`, revision
`main`, with `values-dev.yaml`. Its sync policy is `automated` with `prune` and
`selfHeal`, so:

- a commit to `main` is the deploy. ArgoCD notices the new revision, renders the
  chart with Helm inside its own repo-server, and applies the result;
- an object deleted from the cluster by hand is put back, because Git says it
  should exist;
- a value changed in the cluster by hand is reverted, because Git says something
  else;
- an object deleted from the chart is deleted from the cluster, because `prune`
  is on.

There is no `helm install` in the workflow and no Helm release in the cluster.
ArgoCD uses Helm as a template renderer, not as a release manager, so `helm list
--all-namespaces` is empty while the objects are labelled
`app.kubernetes.io/instance: solar-system` by ArgoCD. CI prints both.

The `AppProject` is not decoration. Every Application belongs to a project, and
ArgoCD's built-in `default` project is the catch-all: any source repository, any
destination, any kind. This one is the narrow version. It allows one repository,
one destination namespace, every namespaced kind inside that namespace, and
exactly one cluster-scoped kind: the `Namespace` the chart renders. A mistake in
the chart cannot reach another namespace or another cluster, and the chart's
cluster-scoped object is permitted explicitly rather than by inheritance.

## Why the app has an init container

The app opens its MongoDB connection once at startup and does not retry it. With
`kubectl apply` the ordering was explicit: database first, wait, then the app.
The chart submits both Deployments at once, so a `wait-for-mongo` init container
does the waiting inside the pod: the app container does not start until the
database answers `db.adminCommand("ping")`. The rollout then reflects the real
dependency instead of a race that usually works.

## The database password is not in this repository

MongoDB requires authentication, and the chart carries no password. The app and
the database both take the credential from one Secret,
`solar-system-mongo-auth` by default (`mongo.auth.existingSecret` renames it),
and the chart never creates that Secret. A SealedSecret does.

Sealed secrets is a controller in `kube-system` with a key pair. Encrypt a
Secret with its public half and commit the result:

```bash
kubectl create secret generic solar-system-mongo-auth \
  --namespace solar-system \
  --from-literal=username=solar \
  --from-literal=password="$(openssl rand -base64 24)" \
  --dry-run=client -o yaml \
| kubeseal --format yaml --namespace solar-system --name solar-system-mongo-auth \
    > sealed/solar-system-mongo-auth.yaml
```

What lands in that file is ciphertext bound to that namespace, that name and
that controller's key. Committing it is the point: the encrypted form is useless
to anyone reading the repository, and the plaintext never appears in a commit, a
values file, a rendered manifest or a CI log. The controller watches for
SealedSecrets, decrypts each one with its private key, and creates the ordinary
Secret the pods read. That Secret is not in Git and not tracked by ArgoCD, so
pruning the Application cannot remove it.

The app's `MONGO_URI` carries no credential, only the address and
`authSource=admin`, because that is the database the root user lives in. The
username and password arrive as `MONGO_USERNAME` and `MONGO_PASSWORD`, both
`secretKeyRef`s, and the app's source passes them to mongoose. The
`wait-for-mongo` init container waits for a ping **as that user**, not for an
open port: an unauthenticated ping answers before Mongo has created the root
user, and a pod that started in that window would be refused and never retry.

### What CI does here, and what a real setup does instead

The controller's key pair is generated the first time it starts, and this
cluster is deleted at the end of every run. The key is therefore new every time,
which means a SealedSecret committed to this repository would decrypt in
exactly one run and be useless ciphertext in the next. So the workflow does the
honest version of the same mechanism: it installs the controller, generates a
random password, seals it against the key that exists right now, applies the
SealedSecret, and waits for the Secret to appear. The SealedSecret it produces
is printed as evidence and thrown away with the cluster. It is the mechanism
that is proven, not the committed artifact.

With a long-lived cluster, the same repository would do this:

1. **Back up the sealing key first.** The key is the `sealed-secrets-key...`
   Secret in `kube-system`. Lose it and every committed SealedSecret is
   unreadable; it belongs in a secret manager, and restoring it is the first
   step of a cluster rebuild.
2. **Seal once, commit the SealedSecret.** The encrypted object lives in
   `sealed/`, ArgoCD applies it like any other manifest, and a password change
   is a pull request like everything else.
3. **Rotate deliberately.** A new password means sealing and committing a new
   SealedSecret. After a key rotation, `kubeseal --re-encrypt` re-wraps the
   existing ones.
4. **Keep the scope tight.** The default scope is strict: a SealedSecret only
   decrypts in the namespace and under the name it was sealed for. That is why
   the same password has to be sealed once per namespace.
5. **Keep the plaintext out of every other path.** No `kubectl create secret`
   with a literal in a shell history, no password in values, no `--set` on a
   command line that CI logs.

What sealed secrets does not do: the Secret it produces is an ordinary Secret in
etcd, readable by anything with read access to Secrets in that namespace. It
protects the credential in Git, not in the cluster. Encryption at rest, RBAC on
Secrets, and External Secrets with Vault or a cloud KMS for real rotation are
the next step, not this one.

## Surviving a drain, and what a budget cannot do

`pdb.yaml` renders a PodDisruptionBudget for the app, `minAvailable` from values:
1 in dev, 2 in prod against 3 replicas.

The budget is enforced by the Eviction API. `kubectl drain`, a node upgrade and
anything else that asks the cluster to move a pod politely go through that API,
and while an eviction would take the app below `minAvailable` Ready pods the
request is refused, so the drain waits instead of taking the app down.

What it does not do is keep the app up when a node dies. A crash, a power loss,
a kernel OOM kill or a container that exits take the pod away without asking
anyone, and the budget has no say in them: it only governs evictions that ask
permission. What covers that case is replicas on more than one node, and even
that limits the damage rather than preventing it. A PodDisruptionBudget is
protection against your own maintenance, not against a node failing.

The dev file is deliberately the awkward case: one replica with `minAvailable 1`
leaves zero disruptions allowed, so a drain of that node blocks until it times
out. The proof therefore runs against a different shape. `values-ci.yaml` asks
for three replicas with `minAvailable 2`, and a second Application deploys it
into `solar-system-ci`. The replicas are declared in Git and applied by ArgoCD,
so what gets drained is the state the repository describes: the job cordons a
node holding one of those pods and drains it, and never scales anything itself.

The earlier version of this test ran `helm upgrade --set app.replicaCount=3`
from inside the job, which stopped being possible the moment replicas came from
Git. Writing cluster state from CI and then proving something about it is not a
proof of the GitOps loop; it is a proof that CI can also change the cluster.

`terminationGracePeriodSeconds: 30` and the `preStop: sleep 5` on the app
container belong to the same story. When a pod is evicted, its endpoint is
removed from the Service and the process gets SIGTERM; without the pause the
process exits before the removal has propagated and a request in that window
gets a 502. During the drain the job samples `/live` once a second through
Traefik, which load-balances across the Ready endpoints, and asserts three
things at the end: every sample was HTTP 200, the Ready count never fell below
three, and no app pod is left on the drained node. The replacement pod is Ready
before the evicted one finishes its grace period, which is exactly why the count
holds at three instead of dipping to two.

## What may talk to what

Seven NetworkPolicies, all in the chart, all enforced by the network policy
controller k3s ships (kube-router) and k3d keeps. Default deny in both
directions, then one object per flow that is actually needed:

| flow | policy |
| --- | --- |
| Traefik in kube-system -> app:3000 | `allow-app-from-ingress` |
| Prometheus in monitoring -> app:3000 | `allow-metrics-from-monitoring` |
| app -> mongo:27017 | `allow-mongo-from-app` (ingress) and `allow-app-egress-mongo` (egress) |
| any pod -> kube-dns:53 | `allow-dns-egress` |
| everything else, both directions | `default-deny-ingress`, `default-deny-egress` |

The app is reachable from the ingress controller and from nothing else, and the
database is reachable from the app and from nothing else, including from other
namespaces. The egress deny also means a pod in this namespace cannot reach the
internet; that is intended, and it is why DNS had to be allowed explicitly.

Two things it does not break. The kubelet's readiness and liveness probes keep
working, because traffic from the node a pod runs on is exempt from
NetworkPolicy by the Kubernetes spec. And image pulls happen in the node's
container runtime rather than in the pod, so a pod's egress rules do not affect
them.

The ingress controller is matched by namespace and pod labels
(`app.kubernetes.io/name: traefik`), both in `values.yaml`. A different
controller means changing that value, not a template.

## Metrics: how Prometheus finds the app

The app serves `/metrics` in the Prometheus text format, and the chart puts
three annotations on the app pods:

```yaml
prometheus.io/scrape: "true"
prometheus.io/port: "3000"
prometheus.io/path: "/metrics"
```

That annotation is the whole integration. Prometheus's pod-discovery job keeps
any pod that carries it and scrapes that pod's own IP, so each replica reports
its own numbers: a counter is a per-process value, and scraping through the
Service would land on a different pod every time and make the series jump
around. Setting `app.metrics.enabled` to false renders no annotation, and the
app disappears from the target list without anything else being touched.

The exposition is written by hand in `app.js` rather than with `prom-client`.
Five metrics are five `# HELP` lines, five `# TYPE` lines and one line per
series; the dependency would buy a lockfile change and a supply chain and
nothing else.

| metric | type | what it answers |
| --- | --- | --- |
| `solar_system_http_requests_total{method,route,status}` | counter | how much traffic, and what it was answered with |
| `solar_system_http_request_duration_seconds` | summary | how long the answers took |
| `solar_system_mongo_ready` | gauge | 1 while mongoose holds a live connection |
| `solar_system_uptime_seconds` | gauge | how long this process has been up |
| `solar_system_process_resident_memory_bytes` | gauge | what the process is holding in memory |

`route` is the route pattern Express matched, not the raw URL, and a request
that matched no route is counted as `unmatched`. Labelling by path is the
fastest way to make a Prometheus fall over: every unknown URL becomes its own
series and never goes away.

The scrape is a flow across namespaces, so it needs a policy:
`allow-metrics-from-monitoring` lets the monitoring namespace's Prometheus pod
reach the app on 3000 and nothing else in that namespace.

What this is not yet: Grafana, alerting rules, an SLO, and retention. Those are
the rest of this rung.

## What CI actually proves

Every push to `main` runs two jobs.

**`Lint and render the chart`** installs pinned Helm (v3.16.3) and kubeconform
(v0.6.7), then:

1. Runs `helm lint` on four value sets: the defaults, dev, prod and ci.
2. Renders the chart with the dev values (`helm template`) and validates every
   object with `kubeconform -strict -ignore-missing-schemas`, so an unknown or
   misspelled field fails the build instead of being dropped by the API server.
3. Does the same for the prod values. Nothing deploys prod; a broken production
   value fails the pull request instead of the cluster.
4. Does the same for `values-ci.yaml`, and asserts in the render that the
   three replicas and `minAvailable 2` the drain test depends on are really
   there.
5. Fails if any rendered credential is not a `secretKeyRef`, or if a literal
   password appears in any render. A password that comes back through values
   fails here, before a cluster exists.
6. Fails if the dev render lost either half of the scrape contract: the
   `prometheus.io/scrape` annotation on the app pods, or the NetworkPolicy that
   lets the monitoring namespace reach them.

**`Deploy with ArgoCD and prove the loop`** is the one that deploys:

1. Creates a k3s cluster with k3d on the runner: one server, two agents. Real
   k3s in a Docker container, not a fake or a dry run.
2. Installs ArgoCD (pinned to v3.6.7) into the cluster with server-side apply,
   waits for the CRDs to be established and for every ArgoCD Deployment to be
   Available, then prints the ArgoCD image it got.
3. Installs sealed-secrets (pinned to v0.41.2) and `kubeseal`, waits for the
   controller, and prints the fingerprint of the certificate it will seal
   against.
4. Generates a random password, seals it with `kubeseal` for each namespace, and
   applies the two SealedSecrets. The plaintext is never printed and never
   written to a file that outlives the step. It then waits for the controller
   to produce the two Secrets and prints their keys and their owner, which is
   the SealedSecret.
5. Creates the two namespaces and applies `argocd/project.yaml`,
   `argocd/application.yaml` and `argocd/application-ci.yaml`. This is the last
   time the job writes anything that is not ArgoCD's: there is no `helm install`
   in the workflow, on purpose, because two deploy paths would make the rest of
   the job meaningless.
6. Waits for both Applications to report `Synced` and `Healthy`, printing each
   status transition, then prints the revision ArgoCD synced for each.
7. Port-forwards the dev Service and curls `/live` (HTTP 200, body
   `{"status":"live"}`) and `/ready` (HTTP 200). A Synced Application that
   deploys a broken app cannot pass this, and `/ready` is now also a statement
   about the credential: it is 200 only while mongoose holds an authenticated
   connection.
8. Sends the same request through Traefik and the Ingress rule
   (`Host: dev.solar.local`, published on the runner's port 8080), so the
   ingress path is exercised, not just applied.
9. Installs Prometheus (pinned to chart 31.3.1) into a `monitoring`
   namespace, with the Alertmanager, the Pushgateway, kube-state-metrics, the
   node-exporter and the persistent volume turned off. There is no scrape
   config anywhere in this repository: Prometheus's pod-discovery job keeps the
   pods that carry the annotation the chart sets.
10. Asks Prometheus, through its own HTTP API, three questions and fails the
    run if any answer is missing: every app pod in both namespaces is a target
    and none of them is failing, `solar_system_http_requests_total` returns a
    non-zero count after five requests were sent through Traefik, and
    `solar_system_mongo_ready` is 1 on all four app pods, which is the app's own
    gauge reading a real database connection. The targets, the query results and
    the first twenty lines of the raw `/metrics` are written to the run page.
11. Asserts the dev values reached the cluster (1 replica, ingress host
   `dev.solar.local`), prints `helm list --all-namespaces` and fails if any
   release exists, and prints the `app.kubernetes.io/instance` label of every
   object to show ArgoCD owns them.
12. Proves self-heal: records the Deployment's UID, deletes the Deployment with
    kubectl, shows it is gone, waits for ArgoCD to recreate it (new UID), waits
    for the rollout, prints the sync ArgoCD ran with
    `initiatedBy: {"automated":true}`, and curls `/live` again for 200.
13. Proves drift correction: scales the Deployment to 4 replicas by hand, shows
    the cluster accepted the change, then waits for ArgoCD to put it back to the
    1 replica Git says, and prints the sync that did it.
14. Proves the password came from the SealedSecret and exists nowhere else:
    prints every credential in both Deployments as a `secretKeyRef`, prints the
    Secret's keys and its owner (the SealedSecret), prints what the app process
    received (username, and the length of the password, never the value), shows
    that Mongo refuses `listDatabases` with no credentials and accepts the one
    from the Secret, and fails if the generated password appears in any tracked
    file.
15. Runs the drain test against the second Application: asserts the three
    replicas came from `values-ci.yaml`, picks a node that is neither mongo's
    nor, where there is a choice, Traefik's, cordons and drains it while
    sampling `/live` once a second through Traefik, then asserts at least 20
    samples, zero non-200 answers, never fewer than three Ready app pods, and no
    app pod left on the drained node. Then it uncordons the node.
16. Keeps the network test from the previous version: the same mongo connection
    attempted from inside the app pod, where the policy must allow it, and from
    a pod in the `default` namespace, where it must be refused. The policies are
    now deployed by ArgoCD, so this also proves they are enforced after the
    switch.
17. Writes the Application status, the empty Helm release list, the objects, the
    `/live` and `/ready` answers, the SealedSecret and the drain samples to the
    run page, dumps ArgoCD, sealed-secrets and cluster state if a step failed,
    and deletes the cluster.

The job is skipped on pull requests. The Application tracks `main`, so a PR run
would sync `main` and prove the wrong commit.

## What CI does not prove

- Nothing is deployed to a permanent cluster, a cloud provider, or a real
  domain. The cluster exists only for the length of one job and is deleted at
  the end.
- **The control plane is throwaway.** ArgoCD runs inside the same k3d cluster it
  deploys into, and dies with the run. A real setup keeps ArgoCD in a long-lived
  management cluster, watching one or many workload clusters, with SSO, RBAC,
  audit, and an ApplicationSet per environment. What is proven here is the loop,
  not the operations around it.
- **The Application and the app are in the same repository.** A commit that
  breaks the chart is also the commit ArgoCD syncs. There is no separate
  environment repository, no pull request gate between "merged" and "deployed",
  and no approval step. That is the main thing a real GitOps setup adds.
- **Automated sync with self-heal means Git always wins**, including over an
  emergency fix applied by hand during an incident. That is a policy choice, and
  a production setup usually pairs it with a documented break-glass path.
- The sync is proven for the dev values only. Prod is linted and rendered, never
  applied, and there is no second Application or ApplicationSet for it.
- ArgoCD state is read through the Kubernetes API (the Application's `.status`)
  rather than the UI or the CLI. The UI is not exposed and no login is
  configured, so nothing here proves the web interface works.
- **The SealedSecret is generated, not committed.** The controller's key is new
  in every run, so a committed SealedSecret would be dead ciphertext by the next
  one. The committed flow, the key backup, the restore after a rebuild and
  `kubeseal --re-encrypt` rotation are documented above, not exercised here.
- The drain test proves one node, one drain, on a three-node cluster where the
  evicted pod has two nodes to land on. It does not prove a rolling node
  replacement, a multi-node loss, or that the cluster has the capacity to
  absorb a drain when it is already full.
- There is no TLS. The ingress listens on plain HTTP; no certificate is
  requested or served.
- No DNS. `dev.solar.local` resolves only because the check sends the `Host`
  header by hand.
- No persistence. MongoDB uses an `emptyDir` with a size limit, so its data is
  lost with the pod, and there is no backup or restore path.
- No high availability. The prod file asks for 3 app replicas but that shape has
  never been scheduled anywhere.
- The network test proves one allowed flow and one denied flow. It is not an
  exhaustive matrix, and it only proves enforcement on kube-router, the
  controller k3s ships.
- The database has one root user, no replica set, and no rotation. There is a
  single credential for the whole stack, no per-service users, no expiry, and
  the Secret the controller produces is an ordinary Secret in etcd, readable by
  anything with read access to Secrets in that namespace. It is there so the
  app's readiness probe can be honest, not as a production database.
- No image signing or digest pinning, no resource autoscaling.
- **The observability is one scrape, not a stack.** Prometheus runs with no
  persistent volume, so its data dies with the run; there is no Grafana, no
  Alertmanager, no recording rules, no SLO and no long-term retention. The
  series are scraped per pod through an annotation, which is the simple
  contract; a real setup with the Prometheus Operator would use a ServiceMonitor
  and would own the scrape config in Git instead of inheriting it from a chart
  default.
- The image tag is `latest`, so a run deploys whatever the other repo pushed
  last. Pinning a digest is a later step.

The image is a public GHCR package, so the cluster pulls it anonymously. The
repository is public too, which is why ArgoCD can clone it with no credential.
A private repository would need a repository secret, and that is the next
project.

## Install it locally on k3s

Prerequisites: Docker, `k3d`, `helm`, `kubectl`, and `git`.

The GitOps way, which is what this repository describes:

```bash
# 1. A local k3s cluster with the ingress published on port 8080
k3d cluster create k3s-prod-sim \
  --agents 1 \
  --port 8080:80@loadbalancer \
  --wait

# 2. ArgoCD itself
kubectl create namespace argocd
kubectl apply --server-side --force-conflicts -n argocd \
  -f https://raw.githubusercontent.com/argoproj/argo-cd/v3.6.7/manifests/install.yaml
kubectl -n argocd wait --for=condition=Available --timeout=600s deployment --all

# 3. Sealed secrets, and the one credential the stack needs
kubectl apply -f https://github.com/bitnami/sealed-secrets/releases/download/v0.41.2/controller.yaml
kubectl -n kube-system rollout status deployment/sealed-secrets-controller
kubectl create namespace solar-system
kubectl create secret generic solar-system-mongo-auth \
  --namespace solar-system \
  --from-literal=username=solar \
  --from-literal=password="$(openssl rand -base64 24)" \
  --dry-run=client -o yaml \
| kubeseal --format yaml --namespace solar-system --name solar-system-mongo-auth \
    > /tmp/solar-system-mongo-auth.sealed.yaml
kubectl apply -f /tmp/solar-system-mongo-auth.sealed.yaml
kubectl -n solar-system get secret solar-system-mongo-auth   # the controller made this

# 4. The project and the Applications. That is the whole deploy.
kubectl apply -f argocd/project.yaml
kubectl apply -f argocd/application.yaml
kubectl apply -f argocd/application-ci.yaml   # optional: the drain test's

# 5. Watch it sync, from the cluster's own record
kubectl -n argocd get application solar-system \
  -o jsonpath='{.status.sync.status} {.status.health.status}{"\n"}'
kubectl -n solar-system get pods,service,ingress

# 6. The UI, if you want it: admin password, then https://localhost:8080
kubectl -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath='{.data.password}' | base64 -d; echo
kubectl -n argocd port-forward svc/argocd-server 8080:443

# 7. Ask the app a question, through the Service
kubectl -n solar-system port-forward service/solar-system 3000:80 &
curl -i http://127.0.0.1:3000/live     # 200 {"status":"live"}
curl -i http://127.0.0.1:3000/ready    # 200 {"status":"ready"} while MongoDB is connected

# 8. Break it on purpose, then watch ArgoCD fix it
kubectl -n solar-system scale deployment/solar-system --replicas=4
kubectl -n solar-system get deployment solar-system -o jsonpath='{.spec.replicas}{"\n"}'
# a few seconds later: 1, because values-dev.yaml says 1

kubectl -n solar-system delete deployment solar-system
kubectl -n solar-system get deployment solar-system   # ArgoCD recreates it

# 9. And through Traefik, the way a user would arrive
echo "127.0.0.1 dev.solar.local" | sudo tee -a /etc/hosts
curl -i http://127.0.0.1:8080/live -H 'Host: dev.solar.local'

# 10. Tear it down
kubectl delete -f argocd/application.yaml
k3d cluster delete k3s-prod-sim
```

Either way the Secret has to exist first, because the chart will not create it:
the SealedSecret from step 3, or for a throwaway experiment
`kubectl create secret generic solar-system-mongo-auth --namespace solar-system
--from-literal=username=solar --from-literal=password=dev-only`. Without it the
pods sit in `CreateContainerConfigError`.

The Helm way still works for a local experiment, with the caveat that it puts a
release in the cluster that ArgoCD does not know about. Do not mix the two in
one cluster:

```bash
helm install solar-system charts/solar-system \
  --namespace solar-system \
  --create-namespace \
  --set namespace.create=false \
  -f charts/solar-system/values-dev.yaml

# Or render and apply without Helm owning a release:
helm template solar-system charts/solar-system \
  --namespace solar-system \
  -f charts/solar-system/values-dev.yaml \
  | kubectl apply -f -

helm uninstall solar-system --namespace solar-system
```

`/live` deliberately does not touch the database: a database outage must not
make Kubernetes restart a healthy process. `/ready` does, so traffic stops
reaching a pod that cannot serve requests.

## Why there is a MongoDB in here

The app's `/ready` endpoint reports `mongoose.connection.readyState === 1`, so
without a database it returns 503 forever, the pod never becomes Ready, and the
rollout never completes. Rather than point the readiness probe at `/live` and
pretend, the chart carries a single-instance MongoDB that makes the probe mean
what it says. Version 4.4 is the newest server the app's mongoose 5.13 driver
can talk to.
