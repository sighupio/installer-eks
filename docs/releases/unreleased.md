# Installer EKS Module Release v4.0.0

Welcome to the latest release of the `installer-eks` module of [`SIGHUP Distribution`](https://github.com/sighupio/distribution)
maintained by team SIGHUP.

This release removes furyagent from the `vpn` module. The VPN instances read their OpenVPN files and the SSH users from the VPN bucket with an instance profile, and furyctl manages the PKI and the client profiles.

## Component Images 🚢

| Component | Supported Version | Previous Version |
| --------- | ----------------- | ---------------- |
| `terraform-aws-modules/terraform-aws-eks` | [`v17.24.0`](https://github.com/terraform-aws-modules/terraform-aws-eks/releases/tag/v17.24.0) | `No Update` |
| `terraform-aws-modules/terraform-aws-vpc` | [`v5.1.2`](https://github.com/terraform-aws-modules/terraform-aws-vpc/releases/tag/v5.1.2) | `No Update` |

## Changes in the VPN module

- The VPN instances no longer run furyagent nor its cron jobs, and hold no IAM keys. The `vpn-sync` systemd timer installs the OpenVPN server files and the SSH keys of the users in `vpn_ssh_users`, at boot and every 5 minutes, reading the bucket with the instance profile of the VPN instances. The instance profile can read only the files the OpenVPN server needs, and never the CA key nor the client keys.
- The VPN instances run Ubuntu 24.04 with OpenVPN 2.6, require IMDSv2 and have an encrypted root disk. The OpenVPN server configuration is unchanged.
- The VPN bucket blocks public access and accepts only TLS requests.
- When the VPN instances are replaced, the new ones are created before the old ones are destroyed and their Elastic IPs move to them only once they exist, so a failed creation leaves the old instances serving the VPN.
- The module no longer creates the PKI, which furyctl creates. Existing clusters keep the PKI that furyagent created.

## Breaking Changes 💔

- Removed the `vpn_furyagent_path` input.
- Removed the `furyagent`, `aws_iam_user_arn` and `aws_iam_policy_arn` outputs, and added the `vpn_bucket_name` and `vpn_iam_role_arn` outputs.
- The `vpn_iam_user_name_override` input now names the IAM role and the instance profile of the VPN instances.
- The VPN instances use the Ubuntu 24.04 AMI published by Canonical (owner `099720109477`).
- OpenVPN clients must be version 2.4 or later.
- Creating and revoking VPN clients needs furyctl and the AWS credentials of the person who runs it, because the furyagent IAM user and its keys are removed.

## Upgrade procedure

Check the [v3.x to v4.0.0 upgrade guide](../upgrades/v3.x-to-v4.0.0.md). The upgrade replaces the VPN instances and keeps the PKI, so existing `.ovpn` profiles keep working, and connected clients lose the VPN for ~2 minutes.

Before the plan the furyagent IAM user must be removed, as the [upgrade guide](../upgrades/v3.x-to-v4.0.0.md#upgrade-of-the-vpn-module) explains, otherwise the plan stops with a dependency cycle. furyctl does it by itself during `furyctl apply --upgrade`.
