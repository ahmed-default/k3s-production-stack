# k3s-production-stack

A Node.js app, its MongoDB, and the Kubernetes objects that run them, deployed
to a real k3s cluster that is created and destroyed inside a GitHub Actions
run. This is the third rung of a DevOps ladder: the app image is built by the
pipeline in [ahmed-default/NodeJS_App](https://github.com/ahmed-default/NodeJS_App)
and pulled from `ghcr.io/ahmed-default/nodejs_app`.

Day 1 is plain YAML on purpose. Helm or Kustomize comes later in the week.

## What CI actually proves

Every push to `main` runs two jobs:

**`Lint the manifests`** installs kubeconform and validates every file in
`k8s/` against the Kubernetes 1.31 schemas with `-strict`, so an unknown or
misspelled field fails the build instead of being ignored by the API server.

**`Deploy to k3s and check the app answers`** does the real work:

1. Installs k3d and creates a k3s cluster (`k3d cluster create`, one server,
   one agent) on the runner. This is genuine k3s, running in a Docker
   container, not a fake or a dry run.
2. Applies `k8s/`, waits for `deployment/mongo` and then for
   `deployment/solar-system` to roll out. `kubectl rollout status` only
   returns when the pods are Ready, and the app pod is only Ready when
   `/ready` returns 200, which requires a live MongoDB connection. A green
   step here means the readiness probe is measuring something real.
3. Port-forwards the ClusterIP Service to the runner and curls `/live`,
   asserting HTTP 200 and the body `{"status":"live"}`. This also proves the
   Service selects the pod.
4. Sends the same request through Traefik and the Ingress rule
   (`Host: solar.local`, published on the runner's port 8080) and asserts
   200 again, so the ingress path is exercised, not just applied.
5. Dumps pods, events and logs if any step failed, and deletes the cluster.

## What CI does not prove

- Nothing is deployed to a permanent cluster, a cloud provider, or a real
  domain. The cluster exists only for the length of one job and is deleted at
  the end.
- There is no TLS. The ingress listens on plain HTTP; no certificate is
  requested or served.
- No DNS. `solar.local` resolves only because the check sends the `Host`
  header by hand.
- No persistence. MongoDB uses an `emptyDir`, so its data is lost with the
  pod, and there is no backup or restore path.
- No high availability. One replica of each workload, one server node, no
  disruption budget, no anti-affinity.
- The database has no authentication and is not a replica set. It is there so
  the app's readiness probe can be honest, not as a production database.
- No secrets management, no network policies, no image signing or digest
  pinning, no resource autoscaling, no observability stack.
- The image tag is `latest`, so a run deploys whatever the other repo pushed
  last. Pinning a digest is a later step.

## Layout

```
k8s/00-namespace.yaml   namespace solar-system
k8s/10-mongo.yaml       MongoDB 4.4 Deployment + ClusterIP Service (the app's /ready needs it)
k8s/20-app.yaml         app Deployment: requests/limits, /live liveness, /ready readiness
k8s/30-service.yaml     ClusterIP Service on port 80 -> container port 3000
k8s/40-ingress.yaml     Traefik Ingress for host solar.local
.github/workflows/ci.yml
```

The image is a public GHCR package, so the cluster pulls it anonymously. No
pull secret and no `GITHUB_TOKEN` is needed for the pull.

## Run it locally on k3s

Prerequisites: Docker, `k3d` and `kubectl`.

```bash
# 1. A local k3s cluster with the ingress published on port 8080
k3d cluster create k3s-prod-sim \
  --agents 1 \
  --port 8080:80@loadbalancer \
  --wait

# 2. The database first, then the app
kubectl apply -f k8s/00-namespace.yaml
kubectl apply -f k8s/10-mongo.yaml
kubectl -n solar-system rollout status deployment/mongo --timeout=180s

kubectl apply -f k8s/20-app.yaml -f k8s/30-service.yaml -f k8s/40-ingress.yaml
kubectl -n solar-system rollout status deployment/solar-system --timeout=180s

# 3. Ask the app a question, through the Service
kubectl -n solar-system port-forward service/solar-system 3000:80 &
curl -i http://127.0.0.1:3000/live     # 200 {"status":"live"}
curl -i http://127.0.0.1:3000/ready    # 200 {"status":"ready"} while MongoDB is connected

# 4. And through Traefik, the way a user would arrive
echo "127.0.0.1 solar.local" | sudo tee -a /etc/hosts
curl -i -H 'Host: solar.local' http://127.0.0.1:8080/live

# 5. Tear it down
k3d cluster delete k3s-prod-sim
```

`/live` deliberately does not touch the database: a database outage must not
make Kubernetes restart a healthy process. `/ready` does, so traffic stops
reaching a pod that cannot serve requests.

## Why there is a MongoDB in here

The app's `/ready` endpoint reports `mongoose.connection.readyState === 1`,
so without a database it returns 503 forever, the pod never becomes Ready,
and the rollout never completes. Rather than point the readiness probe at
`/live` and pretend, the manifests carry a single-instance MongoDB that makes
the probe mean what it says. Version 4.4 is the newest server the app's
mongoose 5.13 driver can talk to.
