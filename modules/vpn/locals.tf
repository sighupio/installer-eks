locals {
  vpc_cidr_block = data.aws_vpc.this.cidr_block

  vpntemplate_vars = {
    bucket                 = aws_s3_bucket.furyagent.bucket,
    region                 = data.aws_region.current.name,
    operator_name          = var.vpn_operator_name,
    openvpn_port           = var.vpn_port,
    openvpn_subnet_network = cidrhost(var.vpn_subnetwork_cidr, 0),
    openvpn_subnet_netmask = cidrnetmask(var.vpn_subnetwork_cidr),
    openvpn_routes = coalesce(
      var.vpn_routes,
      [
        {
          "network" : cidrhost(local.vpc_cidr_block, 0),
          "netmask" : cidrnetmask(local.vpc_cidr_block)
        }
      ]
    ),
    openvpn_dns_servers  = [cidrhost(local.vpc_cidr_block, 2)],
    openvpn_dhparam_bits = var.vpn_dhparams_bits,
    vpn_sync_script      = file("${path.module}/templates/vpn-sync.sh"),
    vpn_sync_service     = file("${path.module}/templates/vpn-sync.service"),
    vpn_sync_timer       = file("${path.module}/templates/vpn-sync.timer"),
  }

  users = var.vpn_ssh_users
  sshkeys_vars = {
    users = local.users
  }
  sshkeys = templatefile("${path.module}/templates/ssh-users.yml", local.sshkeys_vars)
}