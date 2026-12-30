# Copyright (c) 2017-present SIGHUP s.r.l All rights reserved.
# Use of this source code is governed by a BSD-style
# license that can be found in the LICENSE file.
#
# Plan-time checks of the VPN module with a mocked AWS provider, which need no AWS account.
# Run them from modules/vpn with tofu init -backend=false && tofu test

mock_provider "aws" {
  mock_data "aws_vpc" {
    defaults = {
      cidr_block = "10.0.0.0/16"
    }
  }

  mock_data "aws_region" {
    defaults = {
      name = "eu-west-1"
    }
  }

  mock_data "aws_ami" {
    defaults = {
      image_id = "ami-0123456789abcdef0"
    }
  }

  # The provider builds the real JSON, so the mock only needs to be valid JSON.
  mock_data "aws_iam_policy_document" {
    defaults = {
      json = "{}"
    }
  }

  mock_resource "aws_s3_bucket" {
    defaults = {
      arn    = "arn:aws:s3:::fury-vpn-bucket-123"
      bucket = "fury-vpn-bucket-123"
    }
  }
}

mock_provider "local" {}
mock_provider "null" {}

variables {
  name                = "fury"
  vpc_id              = "vpc-0123456789abcdef0"
  public_subnets      = ["subnet-1", "subnet-2"]
  vpn_subnetwork_cidr = "192.168.200.0/24"
  vpn_ssh_users       = ["alice", "bob"]
}

run "bastion" {
  command = apply

  assert {
    condition     = aws_instance.vpn[0].metadata_options[0].http_tokens == "required" && aws_instance.vpn[0].metadata_options[0].http_put_response_hop_limit == 1
    error_message = "IMDSv2 must be required, with hop limit 1."
  }

  assert {
    condition     = aws_instance.vpn[0].root_block_device[0].encrypted
    error_message = "The root disk must be encrypted."
  }

  assert {
    condition     = aws_instance.vpn[0].user_data_replace_on_change
    error_message = "A new cloud-init must replace the instance."
  }

  assert {
    condition     = aws_instance.vpn[0].iam_instance_profile == aws_iam_instance_profile.vpn.name
    error_message = "The bastion must use its instance profile."
  }

  assert {
    condition     = strcontains(local.vpntemplate_vars.vpn_sync_script, "s3api get-object") && !strcontains(aws_instance.vpn[0].user_data, "furyagent")
    error_message = "cloud-init must install vpn-sync and must not reference furyagent."
  }

  assert {
    condition     = strcontains(aws_instance.vpn[0].user_data, "BUCKET=fury-vpn-bucket-123") && strcontains(aws_instance.vpn[0].user_data, "REGION=eu-west-1") && strcontains(aws_instance.vpn[0].user_data, "OPERATOR=sighup")
    error_message = "vpn-sync.env must carry bucket, region and operator."
  }

  assert {
    condition     = !strcontains(aws_instance.vpn[0].user_data, "aws_secret_access_key") && !strcontains(lower(aws_instance.vpn[0].user_data), "secret")
    error_message = "No credentials in user_data."
  }

  assert {
    condition     = tolist(data.aws_ami.ubuntu2404.owners) == tolist(["099720109477"]) && anytrue([for f in data.aws_ami.ubuntu2404.filter : f.name == "name" && contains(f.values, "ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-20261218")])
    error_message = "The AMI must be a pinned build of Canonical's Ubuntu 24.04."
  }

  assert {
    condition     = data.aws_ami.ubuntu2404.include_deprecated == true
    error_message = "The pinned build must still be found after Canonical deprecates it."
  }
}

run "bastion_permissions" {
  command = apply

  assert {
    condition = toset(data.aws_iam_policy_document.vpn.statement[0].resources) == toset([
      "arn:aws:s3:::fury-vpn-bucket-123/pki/vpn/ca.crt",
      "arn:aws:s3:::fury-vpn-bucket-123/pki/vpn/ca.crl",
      "arn:aws:s3:::fury-vpn-bucket-123/pki/vpn/server.crt",
      "arn:aws:s3:::fury-vpn-bucket-123/pki/vpn/server.key",
      "arn:aws:s3:::fury-vpn-bucket-123/pki/vpn/ta.key",
      "arn:aws:s3:::fury-vpn-bucket-123/ssh/ssh-users.yml",
    ])
    error_message = "The bastion may read only the server files and the SSH users, and never ca.key or the client keys."
  }

  assert {
    condition     = toset(data.aws_iam_policy_document.vpn.statement[0].actions) == toset(["s3:GetObject"])
    error_message = "The bastion may only read."
  }

  assert {
    condition     = aws_iam_role.vpn.name == "fury-vpc-0123456789abcdef0-eu-west-1-vpn"
    error_message = "The role keeps the naming of the v3 IAM user."
  }
}

run "bucket" {
  command = apply

  assert {
    condition = alltrue([
      aws_s3_bucket_public_access_block.furyagent.block_public_acls,
      aws_s3_bucket_public_access_block.furyagent.block_public_policy,
      aws_s3_bucket_public_access_block.furyagent.ignore_public_acls,
      aws_s3_bucket_public_access_block.furyagent.restrict_public_buckets,
    ])
    error_message = "The PKI bucket must block every kind of public access."
  }

  assert {
    condition     = data.aws_iam_policy_document.bucket_tls_only.statement[0].effect == "Deny" && anytrue([for c in data.aws_iam_policy_document.bucket_tls_only.statement[0].condition : c.variable == "aws:SecureTransport" && tolist(c.values) == tolist(["false"])])
    error_message = "The bucket policy must deny requests without TLS."
  }

  assert {
    condition     = aws_s3_bucket.furyagent.force_destroy && aws_s3_bucket.furyagent.bucket_prefix == "fury-vpn-bucket-"
    error_message = "The bucket must keep its v3 arguments, or the upgrade would replace it."
  }

  assert {
    condition     = aws_s3_object.ssh_users.key == "ssh/ssh-users.yml" && aws_s3_object.ssh_users.content == "users:\n  - name: alice\n    user_id: alice\n  - name: bob\n    user_id: bob\n"
    error_message = "ssh-users.yml must keep the v3 key and format."
  }

  assert {
    condition     = output.vpn_bucket_name == "fury-vpn-bucket-123"
    error_message = "vpn_bucket_name must be the PKI bucket."
  }
}

run "role_name_override" {
  command = apply

  variables {
    vpn_iam_user_name_override = "custom-vpn"
  }

  assert {
    condition     = aws_iam_role.vpn.name == "custom-vpn" && aws_iam_instance_profile.vpn.name == "custom-vpn"
    error_message = "vpn_iam_user_name_override names the role and the instance profile."
  }
}
