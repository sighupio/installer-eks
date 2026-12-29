data "aws_vpc" "this" {
  id = var.vpc_id
}

data "aws_region" "current" {}

data "aws_ami" "ubuntu2404" {
  # The build is pinned, so that an apply never replaces the VPN instances.
  # This must be maintained with every update to the installer.
  include_deprecated = true
  owners             = ["099720109477"]

  filter {
    name = "name"
    values = [
      "ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-20261218"
    ]
  }
  filter {
    name = "image-type"
    values = [
      "machine"
    ]
  }
  filter {
    name = "virtualization-type"
    values = [
      "hvm"
    ]
  }
}
