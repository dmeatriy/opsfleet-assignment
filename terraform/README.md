# Amazon EKS with Karpenter and EC2 Spot

This proof of concept uses OpenTofu to deploy Amazon EKS in a dedicated VPC. One On-Demand managed node runs Karpenter and the system add-ons. The Karpenter NodePool provisions both x86-64 and AWS Graviton Spot nodes in private subnets across two Availability Zones. One NAT gateway provides outbound access. EKS Pod Identity grants the Karpenter controller its AWS permissions.

## Deploy

Use OpenTofu 1.8 or later, AWS CLI v2, and a `kubectl` version within one minor release of the cluster. Use an AWS identity authorized to create EKS, VPC, EC2, IAM, SQS, EventBridge, and CloudWatch Logs resources. An account using EC2 Spot for the first time needs the [EC2 Spot service-linked role](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/service-linked-roles-spot-instance-requests.html).

Run from `terraform/` in a Bash-compatible shell. Set `AWS_PROFILE` to your AWS CLI profile, and replace the documentation address with the public IPv4 CIDR of the client running OpenTofu and `kubectl`.

```bash
export AWS_PROFILE=your-profile
export TF_VAR_region=eu-central-1
export TF_VAR_cluster_name=opsfleet-poc
export TF_VAR_api_cidrs='["203.0.113.10/32"]'
export KUBECONFIG="$PWD/opsfleet.kubeconfig"

aws sts get-caller-identity
tofu init
tofu apply
aws eks update-kubeconfig --region "$TF_VAR_region" --name "$TF_VAR_cluster_name"
kubectl wait --for=condition=Ready ec2nodeclass/spot nodepool/spot --timeout=5m
```

OpenTofu creates the cluster and its system node before installing Karpenter. Keep the local state file until cleanup completes. The defaults use EKS 1.37, Karpenter 1.15.4, and an explicit Amazon Linux 2023 AMI release. To update the versions, check [EKS versions in your region](https://docs.aws.amazon.com/eks/latest/userguide/kubernetes-versions.html) and the [Karpenter compatibility matrix](https://karpenter.sh/docs/upgrading/compatibility/).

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

## Remove the proof of concept

EKS, the system instance, and the NAT gateway incur charges while the environment is idle. Delete the demo and its NodeClaims while the Karpenter controller is still running, then destroy the stack.

```bash
kubectl delete namespace opsfleet-demo --ignore-not-found --timeout=3m
kubectl delete nodepool spot --ignore-not-found --timeout=5m
kubectl delete nodeclaims -l karpenter.sh/nodepool=spot --ignore-not-found --timeout=5m
kubectl delete ec2nodeclass spot --ignore-not-found --timeout=5m
tofu destroy
```

If a detached VPC CNI network interface blocks deletion, inspect it with `aws ec2 describe-network-interfaces`. Before deleting it and retrying `tofu destroy`, confirm it belongs to the test VPC, has the cluster's `cluster.k8s.amazonaws.com/name` tag, and is `available` with no attachment and `RequesterManaged: false`.

After destruction completes, confirm the EKS cluster and project-tagged resources are gone, including EC2 instances, volumes, the NAT gateway and its Elastic IP.

```bash
aws eks list-clusters --region "$TF_VAR_region" \
  --query "clusters[?@=='$TF_VAR_cluster_name']"
aws resourcegroupstaggingapi get-resources --region "$TF_VAR_region" \
  --tag-filters Key=Project,Values=opsfleet-assignment "Key=Environment,Values=$TF_VAR_cluster_name" \
  --query 'ResourceTagMappingList[].ResourceARN'
```
