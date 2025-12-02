output "bastion_public_ip" {
  value       = aws_instance.bastion_host.public_ip
  description = "Public IP of bastion host"
}

output "bastion_instance_id" {
  value       = aws_instance.bastion_host.id
  description = "Instance ID for SSM access"
}

output "ssh_command" {
  value       = "ssh -i /path/to/${var.bastion_key_pair_name}.pem ec2-user@${aws_instance.bastion_host.public_ip}"
  description = "SSH command to connect to bastion"
}

output "tunnel_command" {
  value       = "ssh -N -L 5432:${aws_db_proxy.metro_db_proxy.endpoint}:5432 -i ~/Projects/realtime-la-metro/${var.bastion_key_pair_name}.pem ec2-user@${aws_instance.bastion_host.public_ip}"
  description = "SSH tunnel command for database access"
}