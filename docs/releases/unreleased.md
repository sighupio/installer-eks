# Installer EKS Module Release v4.0.0

Welcome to the latest release of the `installer-eks` module of [`SIGHUP Distribution`](https://github.com/sighupio/distribution)
maintained by team SIGHUP.

This release removes furyagent from the `vpn` module. furyctl now creates the PKI and manages the client profiles, which was done before with furyagent from the operator's machine. The VPN instances still only read their OpenVPN files and the SSH users from the VPN bucket, but now they use an instance profile instead of furyagent and its IAM keys.

## Component Images 🚢

| Component | Supported Version | Previous Version |
| --------- | ----------------- | ---------------- |
| `terraform-aws-modules/terraform-aws-eks` | [`v17.24.0`](https://github.com/terraform-aws-modules/terraform-aws-eks/releases/tag/v17.24.0) | `No Update` |
| `terraform-aws-modules/terraform-aws-vpc` | [`v5.1.2`](https://github.com/terraform-aws-modules/terraform-aws-vpc/releases/tag/v5.1.2) | `No Update` |

## Changes in the VPN module

- The VPN instances no longer run furyagent nor its cron jobs, and hold no IAM keys. The `vpn-sync` systemd timer installs the OpenVPN server files and the SSH keys of the users in `vpn_ssh_users`, at boot and every 5 minutes, reading the bucket with the instance profile of the VPN instances. The instance profile can read only the files the OpenVPN server needs, and never the CA key nor the client keys.
- The VPN instances run Ubuntu 24.04 with OpenVPN 2.6, require IMDSv2 and have an encrypted root disk. The OpenVPN server configuration is unchanged.
- The VPN instances use the build `ubuntu-noble-24.04-amd64-server-20261218` of the Ubuntu 24.04 AMI, so an unrelated apply no longer replaces them when Canonical publishes a new image.
- The VPN bucket blocks public access and accepts only TLS requests.
- When the VPN instances are replaced, the new ones are created before the old ones are destroyed and their Elastic IPs move to them only once they exist, so a failed creation leaves the old instances serving the VPN.
- The module no longer creates the PKI, which furyctl creates. Existing clusters keep the PKI that furyagent created.

## Breaking Changes 💔

- Removed the `vpn_furyagent_path` input.
- Removed the `furyagent`, `aws_iam_user_arn` and `aws_iam_policy_arn` outputs, and added the `vpn_bucket_name` and `vpn_iam_role_arn` outputs.
- The `vpn_iam_user_name_override` input now names the IAM role and the instance profile of the VPN instances.
- The VPN instances use the Ubuntu 24.04 AMI published by Canonical (owner `099720109477`).
- OpenVPN clients must be version 2.4 or later.
- The upgrade gives the VPN instances new private IPs. If your `eks` module lets only the VPN instances reach the private API, as in `examples/eks-private`, follow the [upgrade guide](../upgrades/v3.x-to-v4.0.0.md#private-api-reachable-only-from-the-vpn-instances) before you upgrade, or you lose access to the API.
- Creating and revoking VPN clients needs furyctl and the AWS credentials of the person who runs it, because the furyagent IAM user and its keys are removed. For a cluster made without SD, use furyctl 0.37.0 or later with `--bucket` and `--region`, see the [upgrade guide](../upgrades/v3.x-to-v4.0.0.md#vpn-clients-of-a-cluster-without-sd).

## Upgrade procedure

Check the [v3.x to v4.0.0 upgrade guide](../upgrades/v3.x-to-v4.0.0.md). The upgrade replaces the VPN instances and keeps the PKI, so existing `.ovpn` profiles keep working, and connected clients lose the VPN for ~2 minutes.

Before the plan the furyagent IAM user must be removed, as the [upgrade guide](../upgrades/v3.x-to-v4.0.0.md#upgrade-of-the-vpn-module) explains, otherwise the plan stops with a dependency cycle. furyctl does it by itself during `furyctl apply --upgrade`.
