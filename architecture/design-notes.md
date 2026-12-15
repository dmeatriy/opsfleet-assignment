# Design notes for Innovate Inc.

[Architecture](README.md) · [Network](#outbound-access) · [Compute](#compute-and-scaling) · [CI/CD](#build-release-and-rollback) · [Recovery](#database-recovery) · [Costs](costs.md)

## Outbound access

The [production diagram](README.md#high-level-architecture) shows two outbound paths. I would start with **A** and confirm the list of external services, expected traffic and any fixed source IP requirements with Innovate Inc. The table compares the same volume of AWS service traffic across two AZs in Frankfurt.

| Decision | A · Private endpoints, no NAT | B · Regional NAT Gateway |
| --- | --- | --- |
| Choose when | All dependencies, including public verification keys, are reachable privately. | Workloads need approved public APIs and the client permits internet access. |
| Routing | No internet default route. Use [interface endpoints](https://docs.aws.amazon.com/eks/latest/userguide/private-clusters.html) with private DNS in both AZs. | Route application subnet traffic for `0.0.0.0/0` through one [regional gateway](https://docs.aws.amazon.com/vpc/latest/userguide/nat-gateways-regional.html) spanning both AZs. |
| Trade-off | Limits reachable services. Each new dependency needs a private path and a policy review. | Easier to integrate public services. Enforce destination restrictions separately from NAT. |
| Fixed cost per month | **$157.68** for nine services in two AZs | **$83.22** for two AZs with one public IPv4 address each |
| Total at 100 GB | $158.68 | $88.42 |
| Total at 2,000 GB | $177.68 | $187.22 |

Both designs attach an internet gateway for [CloudFront VPC origins](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/private-content-vpc-origins.html). Neither requires public subnets. Regional S3 traffic, including ECR image layers, uses a [free S3 gateway endpoint](https://docs.aws.amazon.com/vpc/latest/privatelink/vpc-endpoints-s3.html).

**Validate the no-NAT path in staging.** Start a fresh node with no cached images and deploy the release, including migration and verification jobs. Publish third-party images needed by the cluster to regional ECR in advance. A [first pull through an ECR cache](https://docs.aws.amazon.com/AmazonECR/latest/userguide/vpc-endpoints.html) can require internet access. Test login after the identity provider [rotates its verification keys](https://openid.net/specs/openid-connect-core-1_0.html#RotateSigKeys). If Flask cannot refresh them privately, resolve that dependency or revisit option B before launch.

### Endpoint inventory and pricing

Each estimate assumes EKS Auto Mode, CPU-based pod scaling and 730 hours. It excludes S3 gateway traffic, user requests, separate data transfer charges, filtering infrastructure and third-party API calls. Both options add the same [Argo CD fees and private management endpoint](costs.md#delivery-cost).

- **A.** Assume `ecr.api`, `ecr.dkr`, `ec2`, `eks`, `eks-auth`, `secretsmanager`, `logs`, plus `ssm` and `ssmmessages` for [operator access](https://docs.aws.amazon.com/systems-manager/latest/userguide/setup-create-vpc.html). At [PrivateLink rates](https://aws.amazon.com/privatelink/pricing/), `9 × 2 × 730 × $0.012` plus $0.01/GB. Each additional service across both AZs adds $17.52/month before traffic. Verify the list against the actual deployment and IAM flows.
- **B.** At [NAT and public IPv4 rates](https://aws.amazon.com/vpc/pricing/), `2 × 730 × ($0.052 + $0.005)` plus $0.052/GB. With these assumptions, the two options cost the same near 1,773 GB/month.

Rates come from the December 2026 [AWS price lists](https://docs.aws.amazon.com/awsaccountbilling/latest/aboutv2/using-the-aws-price-list-bulk-api-fetching-price-list-files-manually.html) for `AmazonEC2` and `AmazonVPC` in `eu-central-1`. Reprice the confirmed dependencies and traffic in the [AWS Pricing Calculator](https://calculator.aws/).

## Request handling

Route 53 points `app.example.com` to CloudFront. Enforce HTTPS with an ACM certificate, apply AWS WAF managed rules and rate-limit API requests. Set HSTS and a Content Security Policy that permits only the application and its identity provider.

| CloudFront behavior | Origin and handling |
| --- | --- |
| Default | Keep S3 private with Block Public Access. Scope [Origin Access Control (OAC)](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/private-content-restricting-access-to-s3.html) reads to this distribution in the bucket policy. Cache hashed assets for a year and revalidate `index.html`. Rewrite SPA navigation paths to `/index.html` only on this behavior. |
| `/api` and `/api/*` | Use a [VPC origin](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/private-content-vpc-origins.html) pointing to an internal Application Load Balancer (ALB). Disable caching, pass through API errors and forward methods, query strings, `Host` and [`Authorization`](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/add-origin-custom-headers.html). Use a regional ALB certificate matching the forwarded host. |

Use an external OpenID Connect provider with authorization code flow and PKCE. React holds short-lived access tokens in memory. Flask validates the signature, issuer, audience and expiry, then checks permissions on the requested record. Keep tokens, request bodies and personal data out of logs and URLs.

Use [pod security groups](https://docs.aws.amazon.com/eks/latest/userguide/auto-sgp.html) on EKS Auto Mode with Kubernetes 1.36 or later. The [self-managed Karpenter alternative](#node-provisioning) uses the [VPC CNI configuration](https://docs.aws.amazon.com/eks/latest/userguide/security-groups-for-pods.html) for these rules. Enable [network policy enforcement](https://docs.aws.amazon.com/eks/latest/userguide/auto-net-pol.html). Make sure that each pod needing database access matches the intended policy. Test that an unrelated pod cannot open a connection to PostgreSQL.

## Compute and scaling

![CPU drives the Flask HPA. KEDA can scale future queue workers. If pods cannot fit, EKS Auto Mode provisions capacity at launch. Self-managed Karpenter is an alternative for custom images or rollout control.](scaling.svg)

### Node provisioning

Both options use Karpenter to provision nodes when the Kubernetes scheduler cannot place pods on existing capacity. The main decision is who operates the controllers and maintains node images.

| Decision | [EKS Auto Mode](https://docs.aws.amazon.com/eks/latest/best-practices/automode.html) | [EKS with self-managed Karpenter](https://docs.aws.amazon.com/eks/latest/best-practices/karpenter.html) |
| --- | --- | --- |
| Controllers | AWS runs the node and load balancer controllers outside the workload cluster. | The team installs and upgrades both. Run redundant Karpenter replicas on a small On-Demand managed node group across two AZs. |
| Node lifecycle | AWS manages node images, patching and rotation. Configure placement with `NodePool` and `NodeClass`. | The team selects and tests AMIs, sets replacement policy and configures interruption handling. Use `NodePool` and `EC2NodeClass`. |
| Capacity cost | Pay an additional [management fee](https://aws.amazon.com/eks/pricing/) by instance type and runtime. | Budget for controller capacity and maintenance. There is no Auto Mode fee. |
| Choose when | The team wants AWS to operate the infrastructure and can use the managed images. | Custom images or control over node rollout timing justify owning upgrades and incident response. |

For example, two `m7g.large` nodes running 730 hours each in Frankfurt add **$17.14/month** in Auto Mode fees (`2 × 730 × $0.01174`, [December 2026 AmazonEKS price list](https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AmazonEKS/20261214172032/eu-central-1/index.csv)). Both options also incur EKS control plane and EC2 charges. With private-only egress, reprice endpoints for in-cluster controllers, including Elastic Load Balancing and SQS if using interruption notifications.

For the proposed Auto Mode deployment, use one custom [On-Demand NodePool](https://docs.aws.amazon.com/eks/latest/userguide/create-node-pool.html) across both zones so system pods and Flask can share spare capacity. Cap pool CPU and memory, allow several compatible instance families and reserve Spot for future interruptible jobs.

### Pod scaling

Use Metrics Server for the CPU-based HPA. Set startup and readiness probes, a disruption budget of one unavailable pod and graceful shutdown. Keep the replica count out of the Helm chart so Argo CD leaves scaling to the HPA. Cap each Gunicorn worker's connection pool at two with no overflow. Reserve capacity for draining workers, migration jobs and administration.

**When to add KEDA.** [Kubernetes Event-driven Autoscaling (KEDA)](https://aws.amazon.com/blogs/containers/maximizing-value-with-amazon-eks-auto-mode-strategies-for-visibility-control-and-optimization/) works with both node provisioning options. If requests queue while CPU stays low, check database waits first. If more Flask pods improve latency under load, consider scaling on request rate using [KEDA with CloudWatch](https://keda.sh/docs/2.21/scalers/aws-cloudwatch/). Keep two replicas warm and use one `ScaledObject` for CPU and request rate. Its [generated HPA](https://keda.sh/docs/2.21/reference/faq/) replaces the standalone HPA. Private-only clusters need a [CloudWatch metrics endpoint](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/cloudwatch-and-interface-VPC.html) for that scaler.

If background work appears, give workers their own Deployment. [KEDA](https://keda.sh/docs/2.21/concepts/scaling-deployments/) can wake workers from zero when jobs arrive and scale them back to zero when idle. In the [separate Karpenter test](../terraform/README.md#load-test-results), workers and Spot nodes followed `0 → 1 → 3 → 0`. The first worker took 46 seconds to become ready. That delay may be acceptable for queued work. Keep it off the interactive request path.

### Load tests

**Example growth test.** At one million daily users, 20 API calls per user and 10% of calls in the busiest hour, that hour averages **556 requests/s** (`1,000,000 × 20 × 0.10 ÷ 3,600`). Replace these assumptions with observed traffic. Test the read/write mix and short bursts in a production-sized staging environment, then repeat with one AZ unavailable.

Track API p95 latency, 5xx rate, pending pods, database connections, slow queries and free storage in CloudWatch. Alert the on-call engineer on failed synthetic transactions, sustained errors and backup lag. Encrypt logs, restrict access and set retention limits.

Raise pod and node limits if the API saturates while database latency stays low. If SQL dominates latency, tune queries and indexes first, then resize the writer or add a read replica for lag-tolerant requests. Measure throughput at the agreed p95 latency before committing to a traffic target.

## Build, release and rollback

![GitHub Actions publishes artifacts to ECR and S3 and proposes a configuration change. EKS Capability for Argo CD reads the approved revision through AWS CodeConnections and syncs it to the private Kubernetes API. Nodes pull the pinned image from ECR.](delivery.svg)

GitHub-hosted runners publish artifacts through AWS APIs and test the public CloudFront endpoint. They have no access to the Kubernetes API. The [managed controller reaches private EKS clusters](https://docs.aws.amazon.com/eks/latest/userguide/argocd-comparison.html) from the AWS control plane. Neither outbound option requires a GitHub runner inside the VPC.

### Deployment permissions

- **One capability per cluster.** Keep production deployment credentials in the production account. The shared non-production cluster runs separate Flask Applications for development and staging. [Register each local cluster by ARN](https://docs.aws.amazon.com/eks/latest/userguide/argocd-register-clusters.html). Grant the capability role's EKS access entry cluster-wide reads for discovery and health checks, with writes limited to the required resource types in the target namespaces.
- **Git access.** Connect the configuration repository through [AWS CodeConnections](https://docs.aws.amazon.com/eks/latest/userguide/argocd-configure-repositories.html) in each account. Scope `codeconnections:UseConnection` to that connection ARN. Restrict each [AppProject](https://argo-cd.readthedocs.io/en/stable/user-guide/projects/) to its source, cluster ARN, namespace and resource types. Keep cluster-wide resources in infrastructure code.
- **Operator access.** Make the [Argo CD UI and API private](https://docs.aws.amazon.com/eks/latest/userguide/argocd-private-access.html) by attaching the `eks-capabilities` interface endpoint in both AZs. Allow HTTPS from the private administration host and map [IAM Identity Center groups](https://docs.aws.amazon.com/eks/latest/userguide/argocd-permissions.html) to global and project roles. Git polling requires no inbound webhook.

### Release checks

1. **Build once.** GitHub-hosted runners use short-lived [OIDC roles](https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-in-aws) scoped to the repository and environment, without cluster access. Test against PostgreSQL. Publish a non-root Flask image to non-production ECR with immutable tags and [scanning](https://docs.aws.amazon.com/AmazonECR/latest/userguide/image-scanning-enhanced.html). Block critical findings. For mixed x86 and Graviton nodes, test both and publish a [multi-architecture image](https://docs.aws.amazon.com/AmazonECR/latest/userguide/docker-push-multi-architecture-image.html). Store the Helm chart, React bundle and a manifest of the commit, digest and checksums in versioned S3.
2. **Promote through Git.** Actions opens a staging pull request with the verified chart, environment values and pinned image digest. After merge and sync, test login, reads, writes and cross-user access denial. On approval, a separate role copies the same artifacts to production and verifies their checksums and digest. Require review before merging the production configuration.
3. **Sync Flask.** On merge, Argo CD [renders Helm](https://argo-cd.readthedocs.io/en/stable/user-guide/helm/) and [syncs with self-healing enabled](https://argo-cd.readthedocs.io/en/stable/user-guide/auto_sync/). Omit `spec.replicas` so the HPA controls scaling. A [PreSync Job](https://argo-cd.readthedocs.io/en/stable/user-guide/sync-waves/) runs idempotent migrations under a separate database role. Failure stops the rollout.
4. **Publish React.** Once the API is healthy, a PostSync Job uses Pod Identity to write a success marker under a restricted S3 prefix. Serialize releases per environment. Actions waits for the matching release ID with a timeout, smoke-tests the API through CloudFront, then publishes versioned assets and switches `index.html` last.
5. **Recover.** On failure, halt promotion. Revert the configuration commit so Argo CD restores the previous digest. Restore the previous HTML version if needed. Retain older assets and keep the database schema backward compatible throughout the rollback window.

### Alternatives

Only one deployer should own a Kubernetes release. These alternatives change who applies the manifests and which destinations the VPC must reach.

| When | Alternative | Trade-off |
| --- | --- | --- |
| Releases are infrequent and the fixed GitOps cost matters. | **GitHub Actions + [CodeBuild](https://docs.aws.amazon.com/codebuild/latest/userguide/vpc-support.html)** without NAT. Actions calls [StartBuild](https://docs.aws.amazon.com/codebuild/latest/APIReference/API_StartBuild.html) with the approved release ID. The VPC job uses a pinned ECR tools image, the verified chart from S3 and namespace-scoped Helm access. | Pay for build time and maintain the tools image. Poll the build result, roll back with Helm and check drift separately. |
| The team needs custom Argo CD plugins and has approved GitHub egress. | **Self-managed Argo CD** with regional NAT. The in-cluster repository server polls GitHub over HTTPS using a [read-only GitHub App](https://argo-cd.readthedocs.io/en/stable/user-guide/private-repositories/). Keep the same Git promotion and rollback process. | Restrict outbound destinations separately. The team runs, scales and upgrades the controllers. |

## Database recovery

The [production options](costs.md#production-options) differ in how much infrastructure runs before an outage. Test the [proposed recovery targets](README.md#backups-and-disaster-recovery) against a copy of the expected data volume.

| Option | If the writer's zone fails | If Frankfurt is unavailable |
| --- | --- | --- |
| Lean | Single-AZ RDS has no standby. Wait for recovery or stop writes, restore to a new instance in a healthy AZ and repoint Flask. Recent writes beyond the restore point may be lost. | Rebuild in Ireland and restore from replicated backups. |
| Balanced | RDS switches the database endpoint to its synchronous standby in the other AZ. Flask must reconnect. | Use the same restore procedure as Lean. The standby covers one zone failure only. |
| Warm standby | [Aurora PostgreSQL](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/Concepts.AuroraHighAvailability.html) can promote the reader in the other AZ. | [Aurora Global Database](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/aurora-global-database.html) replicates asynchronously to Ireland. Promote that cluster and direct requests to the waiting application stack. Replication lag can cost recent writes. |

**Scale in steps.** For persistent CPU load, move off burstable instances. For read pressure, tune queries first, then route lag-tolerant requests to an [RDS read replica](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_PostgreSQL.Replication.ReadReplicas.html). Keep reads that must see a just-completed write on the writer. If regional database restore dominates downtime, test [promoting a cross-Region replica](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_ReadRepl.Promote.html) before paying for a full second stack.

### Restore tests

Keep 14 days of point-in-time recovery data. For both RDS options, [copy automated snapshots and transaction logs](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_ReplicateBackups.html) to Ireland using a destination KMS key. Alert on the age of the latest restorable point. For Aurora, retain [continuous backups](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/Aurora.Managing.Backups.html) as well. An accidental deletion can propagate to every replica.

Keep copies of infrastructure state, release artifacts and required secrets in Ireland, with access independent of Frankfurt. Every quarter, restore in isolation, compare recovered records against timestamped test writes and measure time to a successful request through CloudFront.

For **Warm standby**, keep the Irish environment on the tested release with migrations, scheduled jobs and writes disabled. Check [regional engine support](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/Concepts.Aurora_Fea_Regions_DB-eng.Feature.GlobalDatabase.html) and extension compatibility before migrating. Rehearse a [regional failover](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/aurora-global-database-disaster-recovery.html) by blocking the old writer, checking lag, promoting Ireland and validating a write through the Irish API before moving traffic. Re-establish replication before planning failback.
