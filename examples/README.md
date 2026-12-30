# EKS Installer Example

This folder contains working examples of the terraform modules provided by this Fury Installer.

In order to test them, you follow the instructions below.
Note all comments starting with `TASK: ` require you to run some manual action on your computer
that cannot be automated with the following script.

```bash
# First of all, export the needed env vars for the aws provider to work
export AWS_ACCESS_KEY_ID=<YOUR_ACCESS_KEY_ID>
export AWS_SECRET_ACCESS_KEY=<SECRET_ACCESS_KEY>
export AWS_REGION=<YOUR_REGION>

# Bring up the vpc
cd examples/vpc
tofu init
tofu apply

# Bring up the vpn, but only if you plan to spin a private cluster
cd examples/vpn
cp main.auto.tfvars.dist main.auto.tfvars
# TASK: fill in main.auto.tfvars with your data
tofu init
tofu apply

# Create a VPN profile with furyctl 0.37.0 or later and AWS CLI 2.17.34 or later. The first profile also creates the
# VPN PKI, and the VPN instances install it within 5 minutes. Set the region to the one of the provider in main.tf.
furyctl create vpn-client test --bucket "$(tofu output -raw vpn_bucket_name)" --region eu-west-1 \
  --server "$(tofu output -json vpn_ip | jq -r 'join(",")')"
# TASK: import the generated test.ovpn in the openvpn client of your choice (OpenVPN >= 2.4) and turn it on.

# Create a kubernetes cluster. Pick eks-private if you plan to spin a private cluster, or eks-public otherwise.
cd ../eks-private
tofu init
tofu apply

# Once all the above is done you can dump the kube config to a file of your choice
tofu output -raw kubeconfig > /var/tmp/.kubeconfig

# Last but not least, you can verify your cluster is up and running
KUBECONFIG=/var/tmp/.kubeconfig kubectl get nodes

# Destroy the cluster
tofu destroy
```
