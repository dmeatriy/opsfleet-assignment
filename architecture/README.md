# AWS architecture for Innovate Inc.

[Opsfleet assignment](https://trello.com/c/QvPzOfq3) · [1. Accounts](#1-cloud-environment-structure) · [2. Network](#2-network-design) · [3. Compute](#3-compute-platform) · [4. Database](#4-database) · [Open questions](#open-questions)

Innovate Inc. expects a few hundred daily users at launch, with the potential to reach millions. The application handles sensitive user data. The team wants managed Kubernetes and continuous delivery but has limited experience operating cloud infrastructure.

**Recommendation.** Serve React from a private S3 bucket through CloudFront. Run the Flask API on EKS Auto Mode and use RDS for PostgreSQL Multi-AZ. Static traffic stays off the cluster. AWS handles node replacement and database failover.

**Assumptions.** Start in two Availability Zones (AZs) in Frankfurt. Keep encrypted backups in Ireland and rebuild there on demand. Assume no outbound internet access from workloads until the team confirms the external dependencies.

**Cost.** The [Balanced design](costs.md#production-cost-comparison) comes to **about $612/month** for the listed production resources. The estimate excludes traffic, backups, non-production and supporting services such as monitoring. [Lean and Warm standby](costs.md#production-options) cover different recovery requirements.

## High-level architecture

![CloudFront serves React from S3 and routes API requests to Flask in two zones. Start with EKS Auto Mode and a CPU-based HPA. PostgreSQL has a synchronous standby and backups in Ireland. Workloads use private endpoints or a Regional NAT Gateway. EKS Capability for Argo CD reads GitHub outside the VPC in either design.](production.svg)

## 1. Cloud environment structure

I would use **four accounts** in [AWS Organizations](https://docs.aws.amazon.com/organizations/latest/userguide/orgs_best-practices.html). Production gets separate access policies and service quotas, and its costs are easy to identify on the consolidated bill. A separate audit account protects logs if a workload account is compromised. To limit administration, development and staging share an account, as do security and logging.

| Account | Responsibilities |
| --- | --- |
| Management | Consolidated billing, organization policies and IAM Identity Center. No application workloads. |
| Security and logs | Central CloudTrail archive and security findings. Workload roles cannot modify retention or delete audit records. |
| Non-production | One smaller EKS cluster for development and staging, with separate namespaces, quotas and synthetic data. Use Single-AZ PostgreSQL for routine tests. |
| Production | Live application, database and recovery resources. Separate roles for releases, operations and emergency access. |

Require MFA and temporary credentials. Give engineers read-only production access by default and audit elevation. Protect trail configuration and S3 Block Public Access with service control policies. Keep encryption keys and infrastructure state separate by account. Set account budgets and tag resources by service, environment and owner.

## 2. Network design

Use separate VPCs without peering for production (`10.20.0.0/16`) and non-production (`10.30.0.0/16`). Repeat this layout in each production AZ.

| Subnet | Placement | Allowed inbound traffic |
| --- | --- | --- |
| Private ingress `/24` | Internal Application Load Balancer (ALB) and CloudFront VPC origin interfaces | HTTPS 443 from the CloudFront origin security group |
| Private application `/20` | EKS nodes, Flask pods and release jobs | HTTPS 8443 to Flask from the ALB, including health checks |
| Isolated database `/24` | RDS subnet group, local routes only | TLS 5432 from Flask and migration pods |

### Request path and access controls

1. Route 53 points the application hostname to CloudFront. Terminate HTTPS with ACM and apply AWS WAF rules and rate limits. CloudFront reads React assets through [Origin Access Control](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/private-content-restricting-access-to-s3.html). Block direct public access to S3.
2. Send `/api` and `/api/*` through a [VPC origin](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/private-content-vpc-origins.html) to the internal ALB. Disable API caching and forward authorization headers, query strings and the original host. React signs users in with OpenID Connect and PKCE. Flask validates the token and checks access to each requested record.
3. Enforce the table above with security groups, including [pod security groups](https://docs.aws.amazon.com/eks/latest/userguide/auto-sgp.html) on EKS Auto Mode 1.36 or later. Apply default-deny network policies with explicit exceptions for application traffic, DNS, health checks, Pod Identity and required AWS services.
4. Keep the [Kubernetes API private](https://docs.aws.amazon.com/eks/latest/userguide/cluster-endpoint.html). Use EKS access entries and Kubernetes RBAC. Operators can reach the cluster through a private administration host using Systems Manager.

### Outbound access

Choose **private endpoints without NAT** if all dependencies are reachable privately. Verify that a new node can pull every required image and that Flask can refresh the identity provider's public keys after rotation. Managed Argo CD reads GitHub outside the VPC. If the application needs public APIs, evaluate a Regional NAT Gateway and restrict destinations separately.

[Network assumptions, endpoint inventory and NAT comparison](design-notes.md#outbound-access)

## 3. Compute platform

### Workload and capacity

Use **EKS Auto Mode** so AWS operates the node and load balancer controllers. Self-managed Karpenter becomes attractive if the team needs custom node images or tighter control over upgrades. Use one On-Demand NodePool across both AZs, allow compatible instance families and cap total CPU and memory. Budget for two nodes at launch. Reserve Spot for interruptible jobs.

| Component | Starting configuration | Why |
| --- | --- | --- |
| Flask | Gunicorn in a Deployment behind a ClusterIP Service and an internal ALB Ingress | Spread replicas across hosts and zones. Keep at least one pod available during voluntary disruptions. |
| Pod resources | Request 250 millicores and 512 MiB, limit memory to 1 GiB | Set an initial scheduling budget and tune it with load tests. |
| Pod scaling | [Horizontal Pod Autoscaler](https://kubernetes.io/docs/concepts/workloads/autoscaling/horizontal-pod-autoscale/) (HPA), 2–8 replicas at 60% of requested CPU | Keep two pods ready. Auto Mode adds nodes when pending pods no longer fit. |
| Rollout | One extra pod, zero unavailable, readiness probes and graceful shutdown | Keep serving requests while testing the new revision. |

**Connection budget.** Nine pods during a rollout × two Gunicorn workers × two pooled connections gives **36 database connections**. Allow extra room for draining pods, migrations and administration.

**Growth.** Load-test the busiest API calls and track p95 latency, CPU and database pool wait time. Raise the HPA ceiling if more pods reduce latency and PostgreSQL has spare capacity. Consider KEDA if a future worker needs to scale from zero on queue depth.

[Scaling diagram, Karpenter vs. Auto Mode, KEDA and load tests](design-notes.md#compute-and-scaling)

### Container builds and deployment

1. **Build once.** GitHub Actions tests against PostgreSQL, builds a non-root Flask image and publishes it to private ECR using short-lived OIDC credentials. Pin the image by digest, enable immutable tags and block critical scan findings. Store the React bundle and Helm chart in versioned S3.
2. **Promote the tested release.** Deploy to staging through a configuration pull request. Test login, reads, writes and denial of cross-user access. After approval, copy the same verified artifacts to production and merge the production configuration.
3. **Deploy privately.** [EKS Capability for Argo CD](https://docs.aws.amazon.com/eks/latest/userguide/argocd.html) reads the configuration through AWS CodeConnections. Run a backward-compatible migration Job before syncing Flask. After API health checks and smoke tests pass, publish React assets and switch `index.html` last.
4. **Roll back.** Revert the configuration commit to restore the previous image digest. Restore the previous HTML version if needed and retain older assets through the rollback window.

[Delivery diagram, permissions, release checks and alternatives](design-notes.md#build-release-and-rollback)

## 4. Database

Choose an [RDS for PostgreSQL Multi-AZ DB instance](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/Concepts.MultiAZSingleStandby.html). It preserves PostgreSQL compatibility and provides automatic failover to a synchronous standby in the other AZ. The standby cannot serve reads. For read-heavy growth, tune queries first and add a read replica for requests that tolerate lag.

Encrypt storage and backups with KMS. Require [TLS with `verify-full`](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/PostgreSQL.Concepts.General.SSL.html), enable deletion protection and separate application and migration roles. Use [EKS Pod Identity](https://docs.aws.amazon.com/eks/latest/userguide/pod-identities.html) to grant Flask access to its own rotating secret in Secrets Manager. Refresh credentials when reopening connections.

### Backups and disaster recovery

Keep 14 days of point-in-time recovery data. [Replicate snapshots and transaction logs](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_ReplicateBackups.html) to Ireland with a destination key. Keep the infrastructure state, artifacts and secrets needed for recovery accessible there.

The following are **proposed targets** for data loss (RPO) and downtime (RTO). Confirm them with the client and test them in quarterly recovery drills.

| Incident | RPO | RTO | Recovery |
| --- | --- | --- | --- |
| Writer or AZ failure | No committed writes lost | 5 min | [RDS fails over](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/Concepts.MultiAZ.Failover.html). Reconnect through the database endpoint and retry only safe operations. |
| Bad migration or deletion | Last clean point | 2 h | [Restore a new instance](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_PIT.html) and repair affected records while preserving later valid writes. |
| Frankfurt outage | 1 h | 8 h | Block writes in Frankfurt. Recreate the stack in Ireland, restore PostgreSQL and deploy the last good release. Verify reads and writes before switching CloudFront origins. |

[Database alternatives and recovery drills](design-notes.md#database-recovery)

## Open questions

- What monthly budget covers production, testing and usage charges?
- How much downtime and data loss can the business tolerate for a zone failure and a regional outage?
- Where may user requests be processed and data, logs and backups retained? How long must each be kept?
- Which identity provider and external APIs must workloads reach? Are fixed outbound IPs or destination restrictions required?
- Which API calls dominate peak traffic, and what response time should 95% of requests meet?
