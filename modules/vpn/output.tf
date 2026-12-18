output "vpn_ip" {
  description = "VPN instance IP"
  value       = aws_eip.vpn.*.public_ip
}

output "vpn_instances_private_ips" {
  value = [for instance in aws_instance.vpn : instance.private_ip]
}

output "vpn_instances_private_ips_as_cidrs" {
  value = [for instance in aws_instance.vpn : "${instance.private_ip}/32"]
}

output "vpn_bucket_name" {
  description = "Bucket that holds the VPN PKI and the SSH users, read by furyctl and by the bastions"
  value       = aws_s3_bucket.furyagent.bucket
}

output "vpn_iam_role_arn" {
  description = "IAM role of the VPN instances"
  value       = aws_iam_role.vpn.arn
}
