
####################################################################################################
# Files written on your machine on every apply (and removed on destroy):
#   ~/.ssh/aws-postgresql-lab.conf   SSH config: ssh pmm-server / ssh postgresql-source (via the PMM server)
#   ../ansible/inventory.ini         Ansible inventory: the same host names + private IPs + VPC CIDR + volumes, backup bucket
#                                    and the name of the repository passphrase's secret
# postgresql-replica is in both only while it exists (var.postgresql_replica): its values are null without it.
####################################################################################################

resource "local_file" "ssh_config" {
  filename             = pathexpand("~/.ssh/aws-postgresql-lab.conf")
  file_permission      = "0600"
  directory_permission = "0700"
  content = templatefile("${path.module}/ssh_config.tpl", {
    pmm_server_public_ip   = module.pmm_server.pmm_server_public_ip
    postgresql_internal_ip = module.postgresql_ec2_instance.private_ip
    postgresql_replica_ip  = one(module.postgresql_replica[*].private_ip)
    ssh_user               = local.ssh_user
    ssh_private_key_path   = var.ssh_private_key_path
  })
}

resource "local_file" "ansible_inventory" {
  filename             = "${path.module}/../ansible/inventory.ini"
  file_permission      = "0644"
  directory_permission = "0755"
  content = templatefile("${path.module}/ansible_inventory.tpl", {
    pmm_server_private_ip       = module.pmm_server.pmm_server_private_ip
    postgresql_internal_ip      = module.postgresql_ec2_instance.private_ip
    postgresql_data_volume_id   = module.postgresql_ec2_instance.data_volume_id
    postgresql_backup_volume_id = module.postgresql_ec2_instance.backup_volume_id
    # The replica (null without one):
    postgresql_replica_ip               = one(module.postgresql_replica[*].private_ip)
    postgresql_replica_data_volume_id   = one(module.postgresql_replica[*].data_volume_id)
    postgresql_replica_backup_volume_id = one(module.postgresql_replica[*].backup_volume_id)
    vpc_cidr_block                      = module.vpc.vpc_cidr_block
    ssh_user                            = local.ssh_user
    backup_bucket                       = module.backup_bucket.bucket_name
    backup_bucket_region                = module.backup_bucket.bucket_region
    pgbackrest_cipher_secret            = module.lab_secrets.names["pgbackrest-cipher-pass"]
  })
}

# New servers come with new SSH host keys: forget the old ones whenever the servers change.
resource "terraform_data" "reset_known_hosts" {
  triggers_replace = [
    module.pmm_server.pmm_server_public_ip,
    module.postgresql_ec2_instance.private_ip,
    one(module.postgresql_replica[*].private_ip), # a rebuilt replica can come back on the same IP with a new key
  ]

  provisioner "local-exec" {
    command = "rm -f ~/.ssh/aws-postgresql-lab_known_hosts"
  }
}
