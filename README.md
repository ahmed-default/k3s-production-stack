# k3s-production-stack

A Node.js app, its MongoDB, and the Kubernetes objects that run them, packaged
as a Helm chart and deployed to a real k3s cluster that is created and destroyed
inside a GitHub Actions run. This is the third rung of a DevOps ladder: the app
image is built by the pipeline in
[ahmed-default/NodeJS_App](https://github.com/ahmed-default/NodeJS_App) and
pulled from `ghcr.io/ahmed-default/nodejs_app`.

The first version of this repo was plain YAML applied with `kubectl apply`.
It is now one chart with two environments, and the manifests in `k8s/` are gone:
git history holds them if you want to see the before picture.

## The chart

```
charts/solar-system/
  Chart.yaml                     chart metadata (version 0.1.0)
  values.yaml                    every knob, with development-safe defaults
  values-dev.yaml                1 replica, small requests, host dev.solar.local
  values-prod.yaml               3 replicas, real headroom, host solar.local
  templates/
    _helpers.tpl                 names, common labels, per-component selector labels
    namespace.yaml               the namespace itself (optional, see below)
    deployment.yaml              app Deployment: init container, env, probes
    service.yaml                 ClusterIP Service, port 80 -> container port 3000
    ingress.yaml                 Traefik Ingress for the configured host
    mongo.yaml                   MongoDB 4.4 Deployment + ClusterIP Service
```

Six objects come out of a render: the Namespace, the app Deployment, the app
Service, the Ingress, the mongo Deployment and the mongo Service.

What a template may not hardcode lives in `values.yaml`: image repository and
tag, replica count, resource requests and limits, both probe paths and all of
their timings, the ingress host, and the mongo image, database name and storage
size. Changing an environment is a values file, not an edit to a template.

The two environment files differ in things that change how the stack behaves,
not just in cosmetics: replica count (1 vs 3), app and mongo resources, mongo
storage size, and the ingress host, so a dev install cannot answer a request
meant for production.

### Names of the objects

The release is named `solar-system`, so the app objects are `solar-system` and
the database objects are `solar-system-mongo`. Selector labels carry an
`app.kubernetes.io/component` value, so the two Deployments can never select
each other's pods.

### The namespace belongs to whoever creates it

`namespace.create` is `true` by default, which means the chart renders the
Namespace object. That is what you want when you apply the render with
`kubectl`. When you install with `helm install --create-namespace`, Helm creates
the namespace outside the release and will refuse to adopt a second copy of it
(`Namespace "solar-system" exists and cannot be imported into the current
release`), so CI turns the chart's copy off with `--set namespace.create=false`.

### Why the app has an init container

The app opens its MongoDB connection once at startup and does not retry it. With
`kubectl apply` the ordering was explicit: database first, wait, then the app.
Helm submits both Deployments at once, so a `wait-for-mongo` init container does
the waiting inside the pod: the app container does not start until the database
answers `db.adminCommand("ping")`. The rollout then reflects the real dependency
instead of a race that usually works.

## What CI actually proves

Every push to `main` runs two jobs.

**`Lint and render the chart`** installs pinned Helm (v3.16.3) and kubeconform
(v0.6.7), then:

1. Runs `helm lint` on three value sets: the defaults, dev and prod.
2. Renders the chart with the dev values (`helm template`) and validates every
   object with `kubeconform -strict -ignore-missing-schemas`, so an unknown or
   misspelled field fails the build instead of being dropped by the API server.
3. Does the same for the prod values. Nothing deploys prod; a broken production
   value fails the pull request instead of the cluster.

**`Install on k3s and check the app answers`** does the real work:

1. Installs k3d and creates a k3s cluster (`k3d cluster create`, one server, one
   agent) on the runner. This is genuine k3s in a Docker container, not a fake
   or a dry run.
2. Runs `helm install` with the dev values, into a namespace created with
   `--create-namespace`.
3. Waits for `deployment/solar-system-mongo` and then `deployment/solar-system`
   to roll out. `kubectl rollout status` only returns when the pods are Ready,
   and the app pod is only Ready when `/ready` returns 200, which requires a
   live MongoDB connection. A green step here means the readiness probe is
   measuring something real.
4. Asserts that the dev values actually reached the cluster: 1 replica and the
   ingress host `dev.solar.local`, not the defaults happening to look right.
5. Port-forwards the ClusterIP Service to the runner and curls `/live`
   (HTTP 200, body `{"status":"live"}`) and `/ready` (HTTP 200). The
   port-forward goes through the Service, so this also proves the Service
   selects the pod.
6. Sends the same request through Traefik and the Ingress rule
   (`Host: dev.solar.local`, published on the runner's port 8080) and asserts
   200 again, so the ingress path is exercised, not just applied.
7. Dumps the release status, pods, events and logs if any step failed, and
   deletes the cluster.

## What CI does not prove

- Nothing is deployed to a permanent cluster, a cloud provider, or a real
  domain. The cluster exists only for the length of one job and is deleted at
  the end.
- Only the dev values are installed. Prod is linted and rendered, never applied.
- There is no TLS. The ingress listens on plain HTTP; no certificate is
  requested or served.
- No DNS. `dev.solar.local` resolves only because the check sends the `Host`
  header by hand.
- No persistence. MongoDB uses an `emptyDir` with a size limit, so its data is
  lost with the pod, and there is no backup or restore path.
- No high availability. One replica of each workload in the cluster that runs,
  one server node, no disruption budget, no anti-affinity. The prod file asks
  for 3 app replicas but that shape has never been scheduled anywhere.
- The database has no authentication and is not a replica set. It is there so
  the app's readiness probe can be honest, not as a production database.
- No secrets management, no network policies, no image signing or digest
  pinning, no resource autoscaling, no observability stack.
- The image tag is `latest`, so a run deploys whatever the other repo pushed
  last. Pinning a digest is a later step.

The image is a public GHCR package, so the cluster pulls it anonymously. No pull
secret and no `GITHUB_TOKEN` is needed for the pull.

## Install it locally on k3s

Prerequisites: Docker, `k3d`, `helm` and `kubectl`.

```bash
# 1. A local k3s cluster with the ingress published on port 8080
k3d cluster create k3s-prod-sim \
  --agents 1 \
  --port 8080:80@loadbalancer \
  --wait

# 2. Install the chart. Helm creates the namespace, so the chart's own
#    Namespace object is switched off for this path.
helm install solar-system charts/solar-system \
  --namespace solar-system \
  --create-namespace \
  --set namespace.create=false \
  -f charts/solar-system/values-dev.yaml

# 3. Watch it come up
helm list --namespace solar-system
kubectl -n solar-system get pods,service,ingress

# 4. Ask the app a question, through the Service
kubectl -n solar-system port-forward service/solar-system 3000:80 &
curl -i http://127.0.0.1:3000/live     # 200 {"status":"live"}
curl -i http://127.0.0.1:3000/ready    # 200 {"status":"ready"} while MongoDB is connected

# 5. And through Traefik, the way a user would arrive
echo "127.0.0.1 dev.solar.local" | sudo tee -a /etc/hosts
curl -i http://127.0.0.1:8080/live -H 'Host: dev.solar.local'

# 6. Change an environment by changing values, not templates
helm upgrade solar-system charts/solar-system \
  --namespace solar-system \
  --set namespace.create=false \
  -f charts/solar-system/values-prod.yaml

# 7. Tear it down
helm uninstall solar-system --namespace solar-system
k3d cluster delete k3s-prod-sim
```

The other way to apply the chart, without Helm owning the release, is to render
it and pipe it into kubectl. That path keeps the chart's own Namespace object:

```bash
helm template solar-system charts/solar-system \
  --namespace solar-system \
  -f charts/solar-system/values-dev.yaml \
  | kubectl apply -f -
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
