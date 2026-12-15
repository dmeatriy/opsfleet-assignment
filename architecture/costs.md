# AWS cost estimates for Innovate Inc.

[Architecture](README.md) · [Production totals](#production-cost-comparison) · [Regional rates](#assumptions-and-rates) · [Argo CD](#delivery-cost) · [NAT comparison](design-notes.md#outbound-access)

## Production options

I recommend **Balanced** for launch. All three designs keep the same account isolation, private workloads, encryption, access controls and managed Argo CD. The main difference is how quickly the application can recover from a failure.

![Lean costs about $519 per month with Single-AZ RDS. Balanced costs $612 with a synchronous standby in another zone. Both rebuild in Ireland from backups. Warm standby costs $1,871 with EKS and Aurora PostgreSQL running in both regions.](profiles.svg)

- **Lean** fits a pilot if the business accepts downtime and the potential loss of recent writes during a database restore. Two zones for Flask alone cannot keep a database-dependent API available.
- **Balanced** adds automatic database failover for **$68.45/month**. Larger EKS nodes account for another **$25/month**. Both Lean and Balanced rebuild in Ireland from backups.
- **Warm standby** keeps a second EKS cluster and an Aurora secondary in Ireland. Consider it if [recovery drills](design-notes.md#database-recovery) show that a rebuild cannot meet the agreed recovery time.

**Where to save.** If the smaller nodes pass load tests, pair them with Multi-AZ RDS for about **$587/month**. This preserves automatic database failover.

## Production cost comparison

Monthly subtotals in USD for 730 hours of On-Demand capacity. Each running region includes a two-AZ stack and one Flask Application. The last column covers both Frankfurt and Ireland.

| Production resource | Lean | Balanced | Warm standby |
| --- | ---: | ---: | ---: |
| EKS control plane, standard support | $73.00 | $73.00 | $146.00 |
| EC2 nodes, Auto Mode fees and EBS | $153.94 | $178.97 | $345.37 |
| Internal ALB hours | $19.71 | $19.71 | $38.11 |
| [Nine private endpoints](design-notes.md#outbound-access) across two AZs | $157.68 | $157.68 | $302.22 |
| [Managed Argo CD and private UI/API](#delivery-cost) | $46.59 | $46.59 | $86.88 |
| Database instances | $54.02 | $108.77 | $930.02 |
| Database storage | $13.70 | $27.40 | $22.90 |
| **Monthly subtotal** | **$518.64** | **$612.12** | **$1,871.49** |

Budget separately for non-production, backups, traffic and data processing, [Aurora I/O and replicated writes](https://aws.amazon.com/rds/aurora/pricing/), ALB capacity units, DNS, CloudFront, WAF, S3, ECR, CI, security services, monitoring, support and taxes. Reprice after measuring traffic, storage growth and restore requirements. Recreate non-production for active test windows and retain its configuration in code.

## Assumptions and rates

These are example sizes for pricing. Verify them in load tests. Each displayed figure is rounded to cents after calculation from unrounded inputs.

- **Nodes.** Two Linux Arm nodes per region. Allow 100 GB of gp3 storage per node across its OS and data volumes. Lean uses `c7g.large`. Balanced and Warm standby use `m7g.large`. The [NodePool](design-notes.md#node-provisioning) can choose other compatible types as capacity changes.
- **RDS.** Both RDS designs use `db.t4g.medium` and 100 GB of gp3. Use the Multi-AZ rates once for the pair. The extra monthly cost is `730 × ($0.149 − $0.074) + 100 × ($0.274 − $0.137) = $68.45`. Monitor [CPU credit charges](https://aws.amazon.com/rds/postgresql/pricing/) under sustained load.
- **Aurora.** Price two `db.r7g.large` instances and 100 GB of consumed Aurora Standard storage per region. Only Frankfurt accepts production writes during normal operation.
- **Network and delivery.** Use [option A](design-notes.md#outbound-access) plus one `eks-capabilities` endpoint per region. Endpoint hours count once per AZ. The [delivery estimate](#delivery-cost) below also shows non-production, which is excluded here.

| Input | Frankfurt · eu-central-1 | Ireland · eu-west-1 |
| --- | ---: | ---: |
| [EKS control plane](https://aws.amazon.com/eks/pricing/) per hour | $0.10 | $0.10 |
| [EC2](https://aws.amazon.com/ec2/pricing/on-demand/) + Auto Mode per node-hour, c7g.large | $0.0825 + $0.00990 | — |
| EC2 + Auto Mode per node-hour, m7g.large | $0.0978 + $0.01174 | $0.091 + $0.01092 |
| [EBS gp3](https://aws.amazon.com/ebs/pricing/) per GB-month | $0.0952 | $0.088 |
| [ALB](https://aws.amazon.com/elasticloadbalancing/pricing/) per hour | $0.027 | $0.0252 |
| Interface endpoint per AZ-hour | $0.012 | $0.011 |
| Argo CD capability + one Application per hour | $0.037941 + $0.001879 | $0.031622 + $0.001568 |
| Aurora per instance-hour | $0.333 | $0.304 |
| Aurora storage per GB-month | $0.119 | $0.11 |

The [AWS regional price lists](https://docs.aws.amazon.com/awsaccountbilling/latest/aboutv2/using-the-aws-price-list-bulk-api-fetching-price-list-files-manually.html) used here are AmazonRDS `20261214210433`, AmazonEC2 `20261214215958`, AmazonEKS `20261214172032`, AmazonVPC `20261214171413` and AWSELB `20261210175411`.

## Delivery cost

The [EKS fee](https://aws.amazon.com/eks/pricing/) scales with enabled capabilities and managed Applications. Adding Flask replicas leaves the Argo CD fee unchanged. At [Frankfurt rates for December 2026](https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AmazonEKS/20261214172032/eu-central-1/index.csv), each capability costs $0.037941/hour plus $0.001879 per Application per hour. Each VPC adds one [PrivateLink endpoint](https://aws.amazon.com/privatelink/pricing/) for operator access at $0.012 per AZ per hour, separate from the outbound comparison.

| Cluster · 730 hours | Applications | Managed Argo CD | Private UI/API | Total |
| --- | --- | ---: | ---: | ---: |
| Production | 1 · prod | $29.07 | $17.52 | **$46.59** |
| Non-production | 2 · dev and staging | $30.44 | $17.52 | **$47.96** |
| Both clusters | 3 | $59.51 | $35.04 | **$94.55** |

This estimate excludes traffic, CI, artifact storage and cluster costs. For temporary non-production environments, remove the capability and its dedicated endpoint between test windows to stop both hourly charges.

The production subtotal above already includes the production Argo CD charge and its private endpoint. Only add the non-production charge for the hours that environment exists.
