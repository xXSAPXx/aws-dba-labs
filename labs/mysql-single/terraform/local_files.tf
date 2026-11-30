
####################################################################################################
# Files written on your machine on every apply (and removed on destroy):
#   ~/.ssh/aws-mysql-single.conf     SSH config: ssh mysql-pmm / ssh mysql-source (via the PMM server)
#   ../ansible/inventory.ini         Ansible inventory: the same host names + private IPs + VPC CIDR
# The host names differ from postgresql-single's, so both labs can run at the same time.
# mysql-replica is in both only while it exists (var.mysql_replica): its values are null without it.
# The same for the ProxySQL nodes (var.proxysql): an empty list without them.
####################################################################################################

locals {
  proxysql_node_ips = { for name, node in aws_instance.proxysql : name => node.private_ip }
}

resource "local_file" "ssh_config" {
  filename             = pathexpand("~/.ssh/aws-mysql-single.conf")
  file_permission      = "0600"
  directory_permission = "0700"
  content = templatefile("${path.module}/ssh_config.tpl", {
    pmm_server_public_ip = module.pmm_server.pmm_server_public_ip
    mysql_internal_ip    = module.mysql_ec2_instance.private_ip
    mysql_replica_ip     = one(module.mysql_replica[*].private_ip)
    proxysql_nodes       = local.proxysql_node_ips
    proxysql_ssh_user    = local.proxysql_ssh_user
    ssh_user             = local.ssh_user
    ssh_private_key_path = var.ssh_private_key_path
  })
}

resource "local_file" "ansible_inventory" {
  filename             = "${path.module}/../ansible/inventory.ini"
  file_permission      = "0644"
  directory_permission = "0755"
  content = templatefile("${path.module}/ansible_inventory.tpl", {
    pmm_server_private_ip  = module.pmm_server.pmm_server_private_ip
    mysql_internal_ip      = module.mysql_ec2_instance.private_ip
    mysql_data_volume_id   = module.mysql_ec2_instance.data_volume_id
    mysql_backup_volume_id = module.mysql_ec2_instance.backup_volume_id
    # The replica (null without one):
    mysql_replica_ip               = one(module.mysql_replica[*].private_ip)
    mysql_replica_data_volume_id   = one(module.mysql_replica[*].data_volume_id)
    mysql_replica_backup_volume_id = one(module.mysql_replica[*].backup_volume_id)
    # ProxySQL (empty without it): the nodes, their user, and the zone the DNS names are in.
    proxysql_nodes       = local.proxysql_node_ips
    proxysql_ssh_user    = local.proxysql_ssh_user
    lab_dns_zone         = var.proxysql ? local.lab_dns_zone : null
    vpc_cidr_block       = module.vpc.vpc_cidr_block
    backup_bucket        = module.backup_bucket.bucket_name
    backup_bucket_region = module.backup_bucket.bucket_region
    ssh_user             = local.ssh_user
  })
}

# New servers come with new SSH host keys: forget the old ones whenever the servers change.
resource "terraform_data" "reset_known_hosts" {
  triggers_replace = [
    module.pmm_server.pmm_server_public_ip,
    module.mysql_ec2_instance.private_ip,
    one(module.mysql_replica[*].private_ip), # a rebuilt replica can come back on the same IP with a new key
    join(",", values(local.proxysql_node_ips)),
  ]

  provisioner "local-exec" {
    command = "rm -f ~/.ssh/aws-mysql-single_known_hosts"
  }
}
