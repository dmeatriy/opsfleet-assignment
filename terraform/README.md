# Amazon EKS with Karpenter and EC2 Spot

This proof of concept uses OpenTofu to deploy Amazon EKS in a dedicated VPC. One On-Demand managed node runs Karpenter and the system add-ons. The Karpenter NodePool provisions both x86-64 and AWS Graviton Spot nodes in private subnets across two Availability Zones. One NAT gateway provides outbound access. EKS Pod Identity grants the Karpenter controller its AWS permissions.

## Deploy

Use OpenTofu 1.8 or later, Bash, AWS CLI v2, and a `kubectl` version within one minor release of the cluster. Use an AWS identity authorized to manage EKS, VPC, EC2, IAM, SQS, EventBridge, and CloudWatch Logs resources. Teardown uses `tag:GetResources` to discover instant EC2 Fleet requests and calls EC2 to describe and delete eligible Fleet requests and network interfaces. An account using EC2 Spot for the first time needs the [EC2 Spot service-linked role](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/service-linked-roles-spot-instance-requests.html).

Run from `terraform/` in a Bash-compatible shell. Set `AWS_PROFILE` to your AWS CLI profile, and replace the documentation address with the public IPv4 CIDR of the client running OpenTofu and `kubectl`.

```bash
export AWS_PROFILE=your-profile
export TF_VAR_region=eu-central-1
export TF_VAR_cluster_name=opsfleet-poc
export TF_VAR_api_cidrs='["203.0.113.10/32"]'
export KUBECONFIG="$PWD/opsfleet.kubeconfig"

aws sts get-caller-identity
cp .opentofu.lock.hcl .terraform.lock.hcl
tofu init -lockfile=readonly
tofu apply
aws eks update-kubeconfig --region "$TF_VAR_region" --name "$TF_VAR_cluster_name"
kubectl wait --for=condition=Ready ec2nodeclass/spot nodepool/spot --timeout=5m
```

OpenTofu creates the cluster and its system node before installing Karpenter. Keep the local state file until cleanup completes. The defaults use EKS 1.37, Karpenter 1.15.4, and an explicit Amazon Linux 2023 AMI release. To update the versions, check [EKS versions in your region](https://docs.aws.amazon.com/eks/latest/userguide/kubernetes-versions.html) and the [Karpenter compatibility matrix](https://karpenter.sh/docs/upgrading/compatibility/).

The two CLIs use different provider registry addresses. From a clean checkout, `terraform init -lockfile=readonly` and `terraform validate` passed with Terraform 1.17.3 on Windows and Linux (`amd64`). The deploy commands above use the OpenTofu lock, verified with OpenTofu 1.13.11 on Windows. Keep the generated working copy of `.terraform.lock.hcl` local when deploying with OpenTofu.

## Run workloads on x86 and Graviton

```bash
kubectl apply -f examples/spot.yaml
kubectl -n opsfleet-demo wait --for=condition=Available \
  deployment/spot-amd64 deployment/spot-arm64 --timeout=8m
kubectl -n opsfleet-demo get pods -o wide
kubectl get nodes -L kubernetes.io/arch,karpenter.sh/capacity-type,karpenter.sh/nodepool
kubectl -n opsfleet-demo logs deployment/spot-amd64
kubectl -n opsfleet-demo logs deployment/spot-arm64
```

Both Deployments use the same multi-architecture image. Set `kubernetes.io/arch` in your Pod's `nodeSelector` to `amd64` for x86-64 or `arm64` for Graviton. Keep `karpenter.sh/capacity-type: spot` to request Spot capacity. The example containers print `x86_64` and `aarch64`, respectively. Match each Pod's node to the `spot` capacity type and `spot` NodePool in the node listing.

On December 10, 2026, one OpenTofu apply provisioned EKS 1.37 and Karpenter 1.15.4 in `eu-central-1`. Both Deployments became available, and the EC2 API confirmed Spot capacity for both instances.

| Deployment | `uname -m` | EC2 instance type | Capacity |
| --- | --- | --- | --- |
| `spot-amd64` | `x86_64` | `m5.large` | Spot |
| `spot-arm64` | `aarch64` | `c9g.large` | Spot |

The smoke test repeated before the KEDA run also passed on `c5.large` and `c9gd.large`, both Spot.

## Recover from a Spot interruption

With both demo Deployments ready, we used [AWS Fault Injection Service](https://docs.aws.amazon.com/fis/latest/userguide/fis-tutorial-spot-interruptions.html) on December 10, 2026 in `eu-central-1`. The experiment targeted the exact EC2 instance ARN behind `spot-arm64` and used `aws:ec2:send-spot-instance-interruptions` with `durationBeforeInterruption=PT2M`. AWS FIS resolved one target and completed the experiment.

| Checkpoint | Observed result | Time since Karpenter received the warning |
| --- | --- | --- |
| Interruption warning | Karpenter logged `spot_interrupted` and began `CordonAndDrain` on the `c9gd.large` node | 0 s |
| Replacement requested | Karpenter created a new NodeClaim | ~1 s |
| Replacement node ready | A new `m6gd.large` joined the `spot` NodePool, and EC2 confirmed Spot capacity | 33 s |
| Workload recovered | A new `spot-arm64` pod became `Ready` and printed `aarch64` | 36 s |
| Original instance gone | EC2 reported the original instance as `terminated` | ~60 s, first observed |

The `spot-amd64` pod stayed `Ready` on the same `c5.large` Spot node throughout the observed samples. The timings measure one recovery with a single replica per Deployment.

## Exercise queue-driven scaling with KEDA

Start with an empty Spot NodePool. If you ran the previous example, delete the `opsfleet-demo` namespace and wait for `kubectl get nodeclaims` to show zero claims. This optional test uses Helm and OpenSSL. KEDA and Redis run on the system node. The worker targets Graviton Spot and requests 1,100 millicores, so each 2-vCPU instance can fit one worker.

```bash
helm upgrade --install keda keda --repo https://kedacore.github.io/charts \
  --version 2.21.1 --namespace keda --create-namespace \
  --set-string 'nodeSelector.karpenter\.sh/controller=true' --atomic --wait --timeout 5m
kubectl create namespace opsfleet-load
printf '%s' "$(openssl rand -hex 32)" | kubectl -n opsfleet-load create secret generic \
  redis-auth --from-file=password=/dev/stdin
kubectl apply -f examples/keda-load.yaml
kubectl -n opsfleet-load rollout status deployment/redis --timeout=3m
kubectl -n opsfleet-load wait --for=condition=Ready scaledobject/worker --timeout=3m

kubectl -n opsfleet-load exec deployment/redis -- redis-cli RPUSH opsfleet-jobs $(seq 1 12)
kubectl -n opsfleet-load wait --for=jsonpath='{.status.readyReplicas}'=1 deployment/worker --timeout=5m
kubectl -n opsfleet-load exec deployment/redis -- redis-cli RPUSH opsfleet-jobs $(seq 13 102)
kubectl -n opsfleet-load wait --for=jsonpath='{.status.readyReplicas}'=3 deployment/worker --timeout=7m
kubectl -n opsfleet-load get hpa,pods -o wide
kubectl get nodeclaims
```

KEDA targets 20 waiting jobs per worker and caps the deployment at three replicas. Each job simulates two seconds of processing. The worker handles `SIGTERM` so it can acknowledge its current job before exiting. After the queue drains, KEDA scales the deployment to zero and Karpenter removes the empty Spot NodeClaims.

```bash
kubectl -n opsfleet-load wait --for=jsonpath='{.spec.replicas}'=0 deployment/worker --timeout=8m
kubectl -n opsfleet-load exec deployment/redis -- redis-cli LLEN opsfleet-jobs
kubectl -n opsfleet-load exec deployment/redis -- redis-cli SCARD opsfleet-processed
kubectl get nodeclaims
```

Expect an empty queue and 102 completed jobs. Check NodeClaims until the last empty node is removed.

### Load test results

The repeat run on December 10, 2026 used KEDA 2.21.1 on EKS 1.37. The EC2 API confirmed that all three worker instances were Graviton Spot (`c9g.large` and `c9gd.large`).

| Stage | Observed result | Elapsed time |
| --- | --- | --- |
| Empty queue | 0 workers and 0 Spot NodeClaims | Before load |
| Added 12 jobs | 1 ready worker and 1 Spot NodeClaim | 46 seconds after the first wave |
| Added 90 jobs, queue depth 99 | 3 ready workers and 3 Spot NodeClaims | 46 seconds after the second wave |
| Queue drained | All 102 unique jobs acknowledged | 144 seconds after the first wave |
| Idle | 0 workers and 0 Spot NodeClaims while the ScaledObject and NodePool remained active | 168 seconds after the queue drained |

The first trial recorded 101 acknowledgements during scale-in. The repeat used graceful worker termination and a longer HPA scale-down stabilization window. This test measures the response to a synthetic queue backlog.

## Test results at a glance

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/test-results-dark.png">
  <img src="docs/test-results.png" alt="Ready workers and Spot NodeClaims followed 0, 1, 3, and 0 in the KEDA load test. After the Spot interruption warning, the replacement node became ready in 33 seconds and the replacement pod in 36 seconds.">
</picture>

## Remove the proof of concept

EKS, the system instance, and the NAT gateway incur charges while idle. Run the following from the same OpenTofu working directory with the AWS profile and state used to deploy it.

```bash
tofu destroy
```

If you deployed with Terraform, run `terraform destroy` with its original state and lock file.

You can leave the demo workloads running. Helm runs a pre-delete Job on the system node that removes the `spot` NodePool and waits for its NodeClaims while Karpenter is still running. The controller then shuts down, and EKS removes the remaining in-cluster objects, including the optional KEDA demo. The NAT gateway and routes stay in place until EKS is gone.

Before VPC deletion, OpenTofu runs a cleanup script that checks the AWS account and VPC ownership tags. It removes eligible detached VPC CNI interfaces and deletes this environment's instant EC2 Fleet requests after the instances have terminated. If cleanup encounters an unexpected state, it reports the error and keeps the remaining state for a retry. On Windows, use Git Bash or make its `bash.exe` available to the OpenTofu process.

If the environment was deployed from an earlier revision, apply this revision once to install the Helm hook and add the cleanup resource to state, then run `tofu destroy`.

On December 10, 2026, one OpenTofu destroy removed all 77 managed resources with two Spot pods ready and the optional KEDA and Redis demo running. The log confirmed that the pre-delete Job completed before Karpenter stopped, EKS finished deleting before NAT removal, and the cleanup hook removed an intentionally detached CNI-tagged interface. The state was empty and the AWS APIs confirmed that the cluster, instances, volumes, VPC, NAT gateway, and Elastic IP were gone. After correcting Fleet discovery, we verified the revised cleanup against the same retired environment and confirmed deletion of both instant Fleet requests.

After destruction completes, `tofu state list` should be empty. You can also check the EKS and EC2 APIs. The tagging API can still show records for recently terminated resources.

```bash
aws eks list-clusters --region "$TF_VAR_region" \
  --query "clusters[?@=='$TF_VAR_cluster_name']"
aws ec2 describe-instances --region "$TF_VAR_region" \
  --filters "Name=tag:Environment,Values=$TF_VAR_cluster_name" \
    Name=instance-state-name,Values=pending,running,shutting-down,stopping,stopped \
  --query 'Reservations[].Instances[].InstanceId'
```
