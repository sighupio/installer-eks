<!-- BEGIN_TF_DOCS -->

# EKS Installer - vpn module

<!-- <SD-DOCS> -->

## Requirements

| Name | Version |
|------|---------|
| terraform | ~> 1.3  |
| aws | ~> 5.22 |
| external | ~> 2.3  |
| local | ~> 2.4  |
| null | ~> 3.2  |

## Providers

| Name | Version |
|------|---------|
| aws | ~> 5.22 |
| external | ~> 2.3 |
| local | ~> 2.4 |
| null | ~> 3.2 |

## Inputs

| Name | Description | Default | Required |
|------|-------------|---------|:--------:|
| name | Name of the resources. Used as cluster name | n/a | yes |
| public\_subnets | List of IDs of public subnets | `[]` | no |
| tags | A map of tags to add to all resources | `{}` | no |
| vpc\_id | The ID of the VPC | n/a | yes |
| vpn\_dhparams\_bits | Diffie-Hellman (D-H) key size in bytes | `2048` | no |
| vpn\_instance\_disk\_size | VPN main disk size | `50` | no |
| vpn\_instance\_type | EC2 instance type | `"t3.micro"` | no |
| vpn\_instances | number of VPN Servers (bastions) to create | `1` | no |
| vpn\_operator\_cidrs | List of CIDRs allowed to log into the instance via SSH | ```[ "0.0.0.0/0" ]``` | no |
| vpn\_operator\_name | VPN operator name. Used to log into the instance via SSH | `"sighup"` | no |
| vpn\_port | OpenVPN Server listening port | `1194` | no |
| vpn\_routes | VPN routes | `null` | no |
| vpn\_ssh\_users | GitHub users id to sync public rsa keys. Example jnardiello | `[]` | no |
| vpn\_bucket\_name\_prefix | Bucket name prefix for VPN configuration files | `""` | no |
| vpn\_iam\_user\_name\_override | Override the name of the IAM role and instance profile of the VPN instances, if not set it will use the cluster name | `""` | no |
| vpn\_subnetwork\_cidr | CIDR used to assign VPN clients IP addresses, should be different from the network\_cidr | n/a | yes |

## Outputs

| Name | Description |
|------|-------------|
| vpn\_bucket\_name | Bucket that holds the VPN PKI and the SSH users, read by furyctl and by the bastions |
| vpn\_iam\_role\_arn | IAM role of the VPN instances |
| vpn\_instances\_private\_ips | n/a |
| vpn\_instances\_private\_ips\_as\_cidrs | n/a |
| vpn\_ip | VPN instance IP |

## How it works

> [!IMPORTANT]
> The module does not create the PKI. With SD `furyctl apply` creates it in the bucket. For a cluster made with these modules without SD, where furyctl only manages the VPN and its certificates, the first VPN profile made with furyctl 0.37.0 or later creates it, see below.

The bastions run OpenVPN. Their server files (CA certificate, CRL, server certificate and key, tls-auth key) live in the bucket, under `pki/vpn/`; `ssh/ssh-users.yml` lists the GitHub users whose public keys can log in as `vpn_operator_name`.

- furyctl creates the PKI in the bucket and manages the client profiles with `furyctl create vpn-client <name>`, `furyctl delete vpn-client <name>`, `furyctl get vpn-clients` and `furyctl renew vpn-server-certificate`.
- For a cluster made without SD, give the same commands `--bucket` with the `vpn_bucket_name` output and `--region` with the region of the cluster, for example `furyctl create vpn-client <name> --bucket <vpn_bucket_name> --region <region> --server <vpn_ip>`. `create vpn-client` also needs `--server` with the `vpn_ip` of each instance and AWS CLI 2.17.34 or later. This needs furyctl 0.37.0 or later. On a new cluster the first profile creates the PKI, and the bastions install it within 5 minutes, so the first connection can wait that long.
- On each bastion, `vpn-sync` (a systemd timer, at boot and every 5 minutes) installs the server files and rebuilds the operator's `authorized_keys`. It uses the instance profile, which can read only those files and never the CA key nor the client keys.
- The bucket blocks public access and accepts only TLS requests. The instances require IMDSv2 and have an encrypted root disk.

## Tests

```bash
./tests/vpn-sync-test.sh                       # vpn-sync with fake aws, curl and systemctl
tofu init -backend=false && tofu test          # plan-time checks with a mocked AWS provider
```

## Usage

```hcl
/**
 * Copyright (c) 2017-present SIGHUP s.r.l All rights reserved.
 * Use of this source code is governed by a BSD-style
 * license that can be found in the LICENSE file.
 */

terraform {
  required_version = "~> 1.4"
  required_providers {
    local    = "~> 2.4.0"
    null     = "~> 3.2.1"
    aws      = "~> 5.22.0"
    external = "~> 2.3.1"
  }
}

provider "aws" {
  region = "eu-west-1"
}

data "terraform_remote_state" "vpc" {
  backend = "local"
  config = {
    path = "${path.root}/../vpc/terraform.tfstate"
  }
}

module "vpn" {
  source = "../../modules/vpn"

  name = "fury"
  tags = {
    "environment" = "example"
  }

  vpc_id         = data.terraform_remote_state.vpc.outputs.vpc_id
  public_subnets = data.terraform_remote_state.vpc.outputs.public_subnets

  vpn_subnetwork_cidr = "192.168.200.0/24"
  vpn_ssh_users       = var.vpn_ssh_users
}
```

<!-- </SD-DOCS> -->
<!-- END_TF_DOCS -->
