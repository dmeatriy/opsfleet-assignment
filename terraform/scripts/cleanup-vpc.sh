#!/usr/bin/env bash
set -euo pipefail

: "${OPSFLEET_ACCOUNT_ID:?Missing AWS account ID}"
: "${OPSFLEET_REGION:?Missing AWS region}"
: "${OPSFLEET_VPC_ID:?Missing VPC ID}"
: "${OPSFLEET_CLUSTER:?Missing cluster name}"
: "${OPSFLEET_PROJECT:?Missing project tag}"

aws_in_region() {
  aws --region "$OPSFLEET_REGION" --no-cli-pager "$@" | tr -d '\r'
}

account_id=$(aws_in_region sts get-caller-identity --query Account --output text)
if [[ "$account_id" != "$OPSFLEET_ACCOUNT_ID" ]]; then
  echo 'The active AWS identity does not belong to the account in state.' >&2
  exit 1
fi

vpc_filter="Name=vpc-id,Values=$OPSFLEET_VPC_ID"
project_filter="Name=tag:Project,Values=$OPSFLEET_PROJECT"
environment_filter="Name=tag:Environment,Values=$OPSFLEET_CLUSTER"

cleanup_network() {
  local owned_vpc existing_vpc deadline instances interfaces eni_id result

  owned_vpc=$(aws_in_region ec2 describe-vpcs \
    --filters "$vpc_filter" "$project_filter" "$environment_filter" \
    --query 'Vpcs[0].VpcId' --output text)
  if [[ "$owned_vpc" != "$OPSFLEET_VPC_ID" ]]; then
    existing_vpc=$(aws_in_region ec2 describe-vpcs \
      --filters "$vpc_filter" --query 'Vpcs[0].VpcId' --output text)
    if [[ "$existing_vpc" == None ]]; then
      echo 'The VPC is already absent.'
      return
    fi
    echo 'The VPC ownership tags do not match the POC in state.' >&2
    exit 1
  fi

  deadline=$((SECONDS + 120))
  while :; do
    instances=$(aws_in_region ec2 describe-instances \
      --filters "$vpc_filter" "$nonterminal_states" \
      --query 'Reservations[].Instances[].InstanceId' --output text)
    if [[ -z "$instances" ]]; then
      break
    fi
    if (( SECONDS >= deadline )); then
      echo 'EC2 instances are still present in the POC VPC. Retry destroy after they terminate.' >&2
      exit 1
    fi
    sleep 5
  done

  interfaces=$(aws_in_region ec2 describe-network-interfaces \
    --filters "$vpc_filter" "Name=tag:cluster.k8s.amazonaws.com/name,Values=$OPSFLEET_CLUSTER" \
    'Name=status,Values=available' \
    --query 'NetworkInterfaces[?RequesterManaged==`false` && Attachment==`null`].NetworkInterfaceId' \
    --output text)
  while IFS= read -r eni_id; do
    [[ -n "$eni_id" ]] || continue
    if ! result=$(aws_in_region ec2 delete-network-interface --network-interface-id "$eni_id" 2>&1); then
      if [[ "$result" != *InvalidNetworkInterfaceID.NotFound* ]]; then
        printf '%s\n' "$result" >&2
        exit 1
      fi
    fi
    printf 'Detached VPC CNI interface cleaned up: %s\n' "$eni_id"
  done < <(printf '%s\n' "$interfaces" | tr '\t' '\n')
}

cleanup_fleets() {
  local fleet_arns arn fleet_id fleet details_id project environment instance_ids live_instances deleted

  # EC2 only returns instant fleets when asked for specific IDs.
  fleet_arns=$(aws_in_region resourcegroupstaggingapi get-resources --resource-type-filters ec2:fleet \
    --tag-filters "Key=Project,Values=$OPSFLEET_PROJECT" "Key=Environment,Values=$OPSFLEET_CLUSTER" \
    --query 'ResourceTagMappingList[].ResourceARN' --output text)
  while IFS= read -r arn; do
    [[ "$arn" == arn:*:ec2:"$OPSFLEET_REGION":"$OPSFLEET_ACCOUNT_ID":fleet/fleet-* ]] || continue
    fleet_id=${arn##*/}
    if ! fleet=$(aws_in_region ec2 describe-fleets --fleet-ids "$fleet_id" --output text \
      --query 'Fleets[?Type==`"instant"` && FleetState==`"active"`].[FleetId, Tags[?Key==`"Project"`].Value | [0], Tags[?Key==`"Environment"`].Value | [0], join(`" "`, Instances[].InstanceIds[] || `[]`)]' 2>&1); then
      if [[ "$fleet" == *FleetIdDoesNotExist* || "$fleet" == *InvalidFleetId.NotFound* ]]; then
        continue
      fi
      printf '%s\n' "$fleet" >&2
      exit 1
    fi
    [[ -n "$fleet" ]] || continue
    IFS=$'\t' read -r details_id project environment instance_ids <<< "$fleet"
    if [[ "$details_id" != "$fleet_id" || "$project" != "$OPSFLEET_PROJECT" || "$environment" != "$OPSFLEET_CLUSTER" ]]; then
      printf 'EC2 Fleet ownership does not match the POC in state: %s\n' "$fleet_id" >&2
      exit 1
    fi
    if [[ -n "$instance_ids" ]]; then
      live_instances=$(aws_in_region ec2 describe-instances \
        --filters "Name=instance-id,Values=${instance_ids// /,}" "$nonterminal_states" \
        --query 'Reservations[].Instances[].InstanceId' --output text)
      if [[ -n "$live_instances" ]]; then
        printf 'EC2 Fleet still has non-terminated instances: %s\n' "$fleet_id" >&2
        exit 1
      fi
    fi
    deleted=$(aws_in_region ec2 delete-fleets --fleet-ids "$fleet_id" --terminate-instances \
      --query 'length(SuccessfulFleetDeletions || `[]`)' --output text)
    if [[ "$deleted" != 1 ]]; then
      printf 'EC2 did not confirm deletion of fleet %s.\n' "$fleet_id" >&2
      exit 1
    fi
    printf 'Instant EC2 Fleet request deleted: %s\n' "$fleet_id"
  done < <(printf '%s\n' "$fleet_arns" | tr '\t' '\n')
}

nonterminal_states='Name=instance-state-name,Values=pending,running,shutting-down,stopping,stopped'
cleanup_network
cleanup_fleets
echo 'Scoped VPC cleanup complete.'
