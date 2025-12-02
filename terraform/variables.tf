variable "london_metro_function_name" {
  description = "Name of the Lambda function"
  type        = string
  default     = "get_gtfs_rt_data"
}

variable "db_password" {
  description = "Database password"
  type        = string
}

variable "bastion_allowed_ip_cidr" {
  description = "CIDR block allowed to access the bastion host"
  type        = string
}

variable "bastion_key_pair_name" {
  description = "Name of the key pair for bastion host access"
  type        = string
}