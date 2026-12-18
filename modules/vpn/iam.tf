// BASTION ROLE

# The bastion reads its OpenVPN files and the SSH users from the bucket with its instance profile, so
# there are no long-lived keys. It can read only what the server needs, and never the CA key nor the
# client keys.
locals {
  vpn_role_name = coalesce(var.vpn_iam_user_name_override, "${var.name}-${var.vpc_id}-${data.aws_region.current.name}-vpn")

  bastion_readable_objects = [
    "pki/vpn/ca.crt",
    "pki/vpn/ca.crl",
    "pki/vpn/server.crt",
    "pki/vpn/server.key",
    "pki/vpn/ta.key",
    "ssh/ssh-users.yml",
  ]
}

data "aws_iam_policy_document" "vpn_assume_role" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "vpn" {
  statement {
    sid       = "ReadServerFiles"
    actions   = ["s3:GetObject"]
    resources = [for key in local.bastion_readable_objects : "${aws_s3_bucket.furyagent.arn}/${key}"]
  }
}

resource "aws_iam_role" "vpn" {
  name               = local.vpn_role_name
  assume_role_policy = data.aws_iam_policy_document.vpn_assume_role.json

  tags = var.tags
}

# Inline, so that it cannot clash with the name of the v3 managed policy, destroyed in the same apply.
resource "aws_iam_role_policy" "vpn" {
  name   = "vpn-sync"
  role   = aws_iam_role.vpn.id
  policy = data.aws_iam_policy_document.vpn.json
}

resource "aws_iam_instance_profile" "vpn" {
  name = local.vpn_role_name
  role = aws_iam_role.vpn.name

  tags = var.tags
}

data "aws_iam_policy_document" "bucket_tls_only" {
  statement {
    sid     = "DenyInsecureTransport"
    effect  = "Deny"
    actions = ["s3:*"]
    resources = [
      aws_s3_bucket.furyagent.arn,
      "${aws_s3_bucket.furyagent.arn}/*",
    ]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}
