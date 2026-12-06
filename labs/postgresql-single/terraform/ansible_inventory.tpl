# Written by terraform apply (lab: postgresql-single). Rewritten on every apply, do not edit.
# Host names are the aliases from ~/.ssh/aws-postgresql-lab.conf (IPs, user, key, jump via pmm-server).

[pmm_server]
pmm-server private_ip=${pmm_server_private_ip}

[postgresql]
postgresql-source private_ip=${postgresql_internal_ip} data_volume_id=${postgresql_data_volume_id} backup_volume_id=${postgresql_backup_volume_id}

# Empty unless terraform apply -var postgresql_replica=true:
[postgresql_replica]
%{ if postgresql_replica_ip != null ~}
postgresql-replica private_ip=${postgresql_replica_ip} data_volume_id=${postgresql_replica_data_volume_id} backup_volume_id=${postgresql_replica_backup_volume_id}
%{ endif ~}

# Every PostgreSQL server, the source and the replica.
[postgresql_servers:children]
postgresql
postgresql_replica

# pgBackRest's repository and its passphrase's secret (role pgbackrest), the pg_dump folder (role postgresql_backup_script)
[postgresql_servers:vars]
backup_bucket=${backup_bucket}
backup_bucket_region=${backup_bucket_region}
pgbackrest_cipher_secret=${pgbackrest_cipher_secret}

[all:vars]
ansible_user=${ssh_user}
vpc_cidr_block=${vpc_cidr_block}
