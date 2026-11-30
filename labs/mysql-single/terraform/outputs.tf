
# Useful values after terraform apply (also written to the SSH config and the Ansible inventory):
########################################################################################################

output "mysql_ec2_instance_internal_ip" {
  value = module.mysql_ec2_instance.private_ip
}

output "mysql_replica_internal_ip" {
  value       = one(module.mysql_replica[*].private_ip)
  description = "mysql-replica's private IP; null without a replica (var.mysql_replica)"
}

# ProxySQL (var.proxysql): the applications' way in, and the nodes. Null / empty without ProxySQL.
output "proxysql_endpoint" {
  value       = var.proxysql ? "proxysql.${local.lab_dns_zone}:3306" : null
  description = "The internal load balancer in front of proxysql-1..3, as the applications connect to it"
}

output "proxysql_internal_ips" {
  value = local.proxysql_node_ips
}

output "pmm_server_public_ip" {
  value = module.pmm_server.pmm_server_public_ip
}

output "pmm_server_private_ip" {
  value = module.pmm_server.pmm_server_private_ip
}

# PMM UI: log in as admin with the password from ../ansible/credentials/pmm_admin_password
output "pmm_url" {
  value = "https://${module.pmm_server.pmm_server_public_ip}"
}

# Grafana: log in as admin with the password from ../ansible/credentials/grafana_admin_password
output "grafana_url" {
  value = "http://${module.pmm_server.pmm_server_public_ip}:3000"
}

# Prometheus: no login, reachable from your IP only (admin_cidr)
output "prometheus_url" {
  value = "http://${module.pmm_server.pmm_server_public_ip}:9090"
}

# Backups: where the server may write in S3 (its IAM role gives the credentials, no keys on the server)
output "backup_bucket" {
  value = module.backup_bucket.bucket_name
}

output "backup_bucket_region" {
  value = module.backup_bucket.bucket_region
}

output "backup_s3_prefix" {
  description = "The folder the database server may use, e.g. s3://<bucket>/mysql/full/..."
  value       = "s3://${module.backup_bucket.bucket_name}/mysql/"
}

output "mysql_iam_role" {
  value = module.mysql_role.role_name
}

# Secrets Manager: the lab's secrets, readable by the database server (the values are not in the state)
output "secrets" {
  value = module.lab_secrets.names
}
