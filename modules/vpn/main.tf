terraform {
  required_version = "~> 1.3"
  required_providers {
    local    = "~> 2.4"
    null     = "~> 3.2"
    aws      = "~> 5.33"
    external = "~> 2.3"
  }
}

// INSTANCE RELATED STUFF

resource "aws_security_group" "vpn" {
  vpc_id      = data.aws_vpc.this.id
  name_prefix = "${var.name}-"
  tags        = var.tags
}

resource "aws_security_group_rule" "vpn" {
  type              = "ingress"
  from_port         = var.vpn_port
  to_port           = var.vpn_port
  protocol          = "udp"
  cidr_blocks       = var.vpn_operator_cidrs
  security_group_id = aws_security_group.vpn.id
}

resource "aws_security_group_rule" "vpn_ssh" {
  type              = "ingress"
  from_port         = 22
  to_port           = 22
  protocol          = "tcp"
  cidr_blocks       = var.vpn_operator_cidrs
  security_group_id = aws_security_group.vpn.id
}

resource "aws_security_group_rule" "vpn_egress" {
  type              = "egress"
  from_port         = 0
  to_port           = 0
  protocol          = "-1"
  cidr_blocks       = ["0.0.0.0/0"]
  security_group_id = aws_security_group.vpn.id
}

resource "aws_eip" "vpn" {
  count = var.vpn_instances

  domain = "vpc"
  tags   = var.tags
}

resource "aws_instance" "vpn" {
  count = var.vpn_instances

  ami                    = data.aws_ami.ubuntu2404.image_id
  user_data              = templatefile("${path.module}/templates/vpn.yml", local.vpntemplate_vars)
  instance_type          = var.vpn_instance_type
  subnet_id              = element(var.public_subnets, count.index % length(var.public_subnets))
  vpc_security_group_ids = [aws_security_group.vpn.id]
  source_dest_check      = false
  iam_instance_profile   = aws_iam_instance_profile.vpn.name

  # The bastion is configured only at first boot, so a new cloud-init means a new instance. The EIP,
  # and so the client profiles, stay the same.
  user_data_replace_on_change = true

  # The new bastions are created before the old ones are destroyed, so if their creation fails, for
  # example for missing permissions, an AMI not allowed in the account or a quota, the old bastions keep
  # serving the VPN and the operators keep their access to a cluster with a private API.
  lifecycle {
    create_before_destroy = true
  }

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_size = var.vpn_instance_disk_size
    encrypted   = true
  }
  tags = merge({ "Name" : "${var.name}-vpn-${count.index}" }, var.tags)
}

resource "aws_eip_association" "vpn" {
  count = var.vpn_instances

  instance_id   = element(aws_instance.vpn.*.id, count.index)
  allocation_id = element(aws_eip.vpn.*.id, count.index)

  # The EIP moves to the new bastion in one step, and only after the bastion exists, so a failed
  # creation leaves the EIP on the old bastion. Removing the old association afterwards finds it gone,
  # which the provider takes as done.
  allow_reassociation = true

  lifecycle {
    create_before_destroy = true
  }
}


// BUCKET AND IAM
resource "aws_s3_bucket" "furyagent" {
  bucket_prefix = coalesce(var.vpn_bucket_name_prefix, "${var.name}-vpn-bucket-")

  force_destroy = true

  tags = var.tags
}

resource "aws_s3_bucket_ownership_controls" "furyagent" {
  bucket = aws_s3_bucket.furyagent.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_versioning" "furyagent" {
  bucket = aws_s3_bucket.furyagent.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "furyagent" {
  bucket = aws_s3_bucket.furyagent.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# Added in v4 on the existing bucket, which itself does not change. It holds the CA private key, so
# it is never public and is reachable only over TLS.
resource "aws_s3_bucket_public_access_block" "furyagent" {
  bucket = aws_s3_bucket.furyagent.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_policy" "furyagent" {
  bucket = aws_s3_bucket.furyagent.id
  policy = data.aws_iam_policy_document.bucket_tls_only.json

  depends_on = [aws_s3_bucket_public_access_block.furyagent]
}

// SSH USERS

# Read by vpn-sync on the bastion. Same key and format as in v3.
resource "aws_s3_object" "ssh_users" {
  bucket       = aws_s3_bucket.furyagent.id
  key          = "ssh/ssh-users.yml"
  content      = local.sshkeys
  content_type = "application/yaml"
}
