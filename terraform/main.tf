terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }

    null = {
      source  = "hashicorp/null"
      version = "~> 3.0"
    }
  }
}

# Configure the AWS Provider
provider "aws" {
  region = "us-east-2"

}

#lambda log group
resource "aws_cloudwatch_log_group" "london_metro_log_group" {
  name = "/aws/lambda/${var.london_metro_function_name}"
  retention_in_days = 1

  tags = {
    Environment = "production"
    Application = "london_metro"
    Function   = var.london_metro_function_name
  }
}

#firehose delivery stream log group

resource "aws_cloudwatch_log_group" "london_metro_firehose_log_group" {
  name = "/aws/kinesisfirehose/london-metro-data-stream"
  retention_in_days = 1

  tags = {
    Environment = "production"
    Application = "london_metro"
  }
}

resource "aws_cloudwatch_log_stream" "london_metro_firehose_log_stream" {
  name           = "S3Delivery"
  log_group_name = aws_cloudwatch_log_group.london_metro_firehose_log_group.name
}
# IAM policy document for Lambda assume role
data "aws_iam_policy_document" "assume_role" {
  statement {
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }

    actions = ["sts:AssumeRole"]
  }
}

# IAM role for Lambda execution
resource "aws_iam_role" "london_metro_lambda_role" {
  name               = "lambda_execution_role"
  assume_role_policy = data.aws_iam_policy_document.assume_role.json
}

data "aws_iam_policy_document" "london_metro_lambda_policy" {
  statement {
    effect    = "Allow"
    actions   = [
      "logs:CreateLogGroup",
      "logs:CreateLogStream",
      "logs:PutLogEvents"
    ]
    resources = ["arn:aws:logs:*:*:*"]
  }

  statement {
    effect = "Allow"
    actions = [
      "firehose:PutRecord"
    ]
    resources = ["arn:aws:firehose:*:*:deliverystream/london-metro-data-stream"] 
  }

  statement {
    effect = "Allow"
    actions = [
      "secretsmanager:GetSecretValue"
    ]
    resources = [aws_secretsmanager_secret.metro_db_credentials.arn]
    
  }
}

resource "aws_iam_policy" "london_metro_lambda_policy" {
  name        = "london-metro-lambda-policy"
  description = "adds the permissions for lambda to write logs to cloudwatch"
  policy      = data.aws_iam_policy_document.london_metro_lambda_policy.json
}

#attaching logging policy to lambda role
resource "aws_iam_role_policy_attachment" "london_metro_lambda_policy-attach" {
  role       = aws_iam_role.london_metro_lambda_role.name
  policy_arn = aws_iam_policy.london_metro_lambda_policy.arn
}

#attaching vpc policy to lambda role
resource "aws_iam_role_policy_attachment" "london_metro_vpc-attach" {
  role       = aws_iam_role.london_metro_lambda_role.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

# IAM role for eventbridge
data "aws_iam_policy_document" "assume__scheduler_role" {
  statement {
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["scheduler.amazonaws.com"]
    }

    actions = ["sts:AssumeRole"]
  }
}

resource "aws_iam_role" "scheduler_execution_role" {
  name               = "scheduler_execution_role"
  assume_role_policy = data.aws_iam_policy_document.assume__scheduler_role.json
}

data "aws_iam_policy_document" "scheduler_policy" {
  statement {
    effect    = "Allow"
    actions   = ["lambda:InvokeFunction"]
    resources = ["*"]
  }
}

resource "aws_iam_policy" "scheduler_policy" {
  name        = "london-scheduler-policy"
  description = "addes the permissions for scheduler to invoke lambda function"
  policy      = data.aws_iam_policy_document.scheduler_policy.json
}

resource "aws_iam_role_policy_attachment" "scheduler_policy-attach" {
  role       = aws_iam_role.scheduler_execution_role.name
  policy_arn = aws_iam_policy.scheduler_policy.arn
}

# Build psycopg2 Lambda layer since it requires native dependencies
# This uses a null_resource to run a local-exec provisioner that builds the layer using a Docker container
resource "null_resource" "build_psycopg2_layer" {
  triggers = {
    requirements = filemd5("${path.module}/layer_requirements.txt")
    build_number = "2"
  }

  provisioner "local-exec" {
    command = <<EOF
      rm -rf layer_build psycopg2_layer.zip
      mkdir -p layer_build
      docker run --rm --platform linux/amd64 \
        -v "${path.module}/layer_build:/output" \
        --entrypoint /bin/bash \
        public.ecr.aws/lambda/python:3.12 \
        -c "mkdir -p /output/python && pip install psycopg2-binary==2.9.9 -t /output/python/"
      cd layer_build && zip -r ../psycopg2_layer.zip python/ && cd ..
      rm -rf layer_build
    EOF
    working_dir = path.module
  }
}

# Create the Lambda layer
resource "aws_lambda_layer_version" "psycopg2" {
  filename            = "${path.module}/psycopg2_layer.zip"
  layer_name          = "psycopg2-layer"
  compatible_runtimes = ["python3.12"]
  description         = "psycopg2-binary for PostgreSQL connections"
  
  depends_on = [null_resource.build_psycopg2_layer]
}
# Lambda function
resource "aws_lambda_function" "london_gtfs_rt_feed" {
  filename         = "/Users/princeaker/Projects/realtime-la-metro/lambda/deployment_package.zip"
  function_name    = var.london_metro_function_name
  role             = aws_iam_role.london_metro_lambda_role.arn
  memory_size      = 150
  handler          = "lambda_function.lambda_handler"
  runtime = "python3.12"

  source_code_hash = filebase64sha256("/Users/princeaker/Projects/realtime-la-metro/lambda/deployment_package.zip")

  #Could not install psycopg2 directly in the lambda package due to compatibility issues
  # Using AWS Lambda Layer for psycopg2
  layers = [aws_lambda_layer_version.psycopg2.arn]

  timeout = 60

  vpc_config {
    subnet_ids         = [aws_subnet.private_subnet_1.id, aws_subnet.private_subnet_2.id]
    security_group_ids = [aws_security_group.lambda_sg.id]
  }

  environment {
    variables = {
      FIREHOSE_STREAM_NAME = aws_kinesis_firehose_delivery_stream.london_metro_stream.name
      DB_PROXY_ENDPOINT    = aws_db_proxy.metro_db_proxy.endpoint
      DB_NAME              = aws_db_instance.london_metro_db.db_name
      DB_USER              = aws_db_instance.london_metro_db.username
      SECRET_ARN           = aws_secretsmanager_secret.metro_db_credentials.arn
    }
  }

  # Ensure IAM role and log group are ready
  depends_on = [
    aws_iam_role_policy_attachment.london_metro_lambda_policy-attach,
    aws_cloudwatch_log_group.london_metro_log_group
  ]

  tags = {
    Environment = "production"
    Application = "london_metro"
  }
}

resource "aws_scheduler_schedule" "london_rt_schedule" {
  name       = "london-rt-schedule"
  group_name = "default"

  flexible_time_window {
    mode = "OFF"
  }

  schedule_expression = "rate(5 minutes)"

  target {
    arn      = aws_lambda_function.london_gtfs_rt_feed.arn
    role_arn = aws_iam_role.scheduler_execution_role.arn
  }
}


resource "aws_s3_bucket" "bucket" {
  bucket = "pa-london-metro-gtfs-rt-bucket"
}

resource "aws_iam_role" "firehose_role" {
  name = "london_metro_firehose_role"

  assume_role_policy = jsonencode({
    "Version": "2012-10-17"
    "Statement": [
      {
        "Action": "sts:AssumeRole"
        "Principal": {
          "Service": "firehose.amazonaws.com"
        }
        "Effect": "Allow"
        Sid   = ""

      }
    ]
  })
}

resource "aws_kinesis_firehose_delivery_stream" "london_metro_stream" {
  name        = "london-metro-data-stream"
  destination = "extended_s3"

  extended_s3_configuration {
    role_arn   = "${aws_iam_role.firehose_role.arn}"
    bucket_arn = "${aws_s3_bucket.bucket.arn}"

    # buffering_size     = 64    # MB
    # buffering_interval = 300   # seconds

    # dynamic_partitioning_configuration {
    #   enabled = true
    # }

    # prefix = "feed_type=!{partitionKeyFromQuery:feed_type}/dt=!{timestamp:yyyy-MM-dd}/hour=!{timestamp:HH}/"
    # error_output_prefix = "processing-failed/"

    # processing_configuration {
    #   enabled = true

    #   # 1) Extract partition keys from JSON using JQ
    #   processors {
    #     type = "MetadataExtraction"
    #     parameters {
    #       parameter_name  = "MetadataExtractionQuery"
    #       # Pull the 'feed_type' field from each JSON record
    #       parameter_value = "{feed_type: .feed_type}"
    #     }
    #     parameters {
    #       parameter_name  = "JsonParsingEngine"
    #       parameter_value = "JQ-1.6"
    #     }
    #   }
    # }

    cloudwatch_logging_options {
    enabled         = true
    log_group_name  = "/aws/kinesisfirehose/london-metro-data-stream"
    log_stream_name = "S3Delivery"
    }

  }
  depends_on = [ aws_cloudwatch_log_group.london_metro_firehose_log_group ]
  
}

resource "aws_iam_role_policy" "firehose_policy" {
  name = "london_metro_firehose_policy"
  role = aws_iam_role.firehose_role.id

  # Terraform's "jsonencode" function converts a
  # Terraform expression result to valid JSON syntax.
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = [
          "s3:GetObject",
          "s3:ListBucket",
          "s3:PutObject",
          "s3:PutObjectAcl",
        ]
        Effect   = "Allow"
        Resource = [
          aws_s3_bucket.bucket.arn, 
          "${aws_s3_bucket.bucket.arn}/*"
        ]
      },
    
      {
        Action = [
          "logs:putLogEvents",
        ]
        Effect   = "Allow"
        Resource = "*"
      },
    ]
  })
}

resource "aws_vpc" "metro-vpc" {
  cidr_block = "10.0.0.0/16"
  enable_dns_support = true
  enable_dns_hostnames = true

  tags = {
    Name = "metro_vpc"
  }
}

resource "aws_subnet" "subnet-1" {
  vpc_id     = aws_vpc.metro-vpc.id
  cidr_block = "10.0.1.0/24"
  map_public_ip_on_launch = true

  tags = {
    Name = "metro-public-subnet"
  }
}

resource "aws_subnet" "private_subnet_1" {
  vpc_id                  = aws_vpc.metro-vpc.id
  cidr_block              = "10.0.2.0/24"
  availability_zone       = "us-east-2a"
  map_public_ip_on_launch = false

  tags = {
    Name = "metro-private-subnet-1"
  }
}

resource "aws_subnet" "private_subnet_2" {
  vpc_id                  = aws_vpc.metro-vpc.id
  cidr_block              = "10.0.3.0/24"
  availability_zone       = "us-east-2b"
  map_public_ip_on_launch = false

  tags = {
    Name = "metro-private-subnet-2"
  }
}

resource "aws_db_subnet_group" "metro_db_subnet_group" {
  name       = "metro-db-subnet-group"
  subnet_ids = [aws_subnet.private_subnet_1.id, aws_subnet.private_subnet_2.id]

  tags = {
    Name = "Metro DB Subnet Group"
  }
}


# Create security group to act as a virtual firewall for the RDS instance
# Controls which IP traffic is allowed to reach the database
resource "aws_security_group" "lambda_sg" {
  name        = "metro_lambda_security_group"
  description = "Security group for London Metro Lambda function"
  vpc_id = aws_vpc.metro-vpc.id
  ingress {
    from_port   = 5432
    to_port     = 5432
    protocol    = "tcp"
    cidr_blocks = [aws_vpc.metro-vpc.cidr_block]
  }

  #Port 443 is used for HTTPS traffic. When your Lambda function makes API calls to AWS services 
  #like Secrets Manager through a VPC endpoint, those calls use HTTPS (port 443)
  ingress {
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    self        = true  # Allow traffic from same security group
  }
  

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_db_instance" "london_metro_db" {
  identifier = "london-metro-db-instance"
  allocated_storage    = 20
  db_name = "metrodb"
  allow_major_version_upgrade = true
  storage_type         = "gp2"
  engine               = "postgres"
  instance_class       = "db.t3.micro"
  db_subnet_group_name = aws_db_subnet_group.metro_db_subnet_group.name
  username             = "postgres_user"
  password             = var.db_password
  multi_az = false
  port = 5432
  skip_final_snapshot  = true

  enabled_cloudwatch_logs_exports = ["postgresql"]

  tags = {
    Environment = "production"
    Application = "london_metro"
  }
}

resource "aws_internet_gateway" "metro-igw" {
  vpc_id = aws_vpc.metro-vpc.id
}

resource "aws_route_table" "lambda_rt" {
  vpc_id = aws_vpc.metro-vpc.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.metro-igw.id
  }

  tags = {
    Name = "basic route"
  }
}
resource "aws_route_table_association" "metro_public" {
  subnet_id      = aws_subnet.subnet-1.id
  route_table_id = aws_route_table.lambda_rt.id
}

resource "aws_eip" "lambda_eip" {
  domain   = "vpc"

  tags = {
    Name = "metro lambda EIP"
  }
}

resource "aws_nat_gateway" "metro-nat-gw" {
  # do more research to understand elastic ip allocation
  allocation_id = aws_eip.lambda_eip.id
  subnet_id     = aws_subnet.subnet-1.id
  tags = {
    Name = "gw NAT"
  }

  # To ensure proper ordering, it is recommended to add an explicit dependency
  # on the Internet Gateway for the VPC.
  depends_on = [aws_internet_gateway.metro-igw]
}

resource "aws_route_table" "nat_rt" {
  vpc_id = aws_vpc.metro-vpc.id

  route {
    cidr_block = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.metro-nat-gw.id
  }
}

resource "aws_route_table_association" "metro_private_1" {
  subnet_id      = aws_subnet.private_subnet_1.id
  route_table_id = aws_route_table.nat_rt.id
}

resource "aws_route_table_association" "metro_private_2" {
  subnet_id      = aws_subnet.private_subnet_2.id
  route_table_id = aws_route_table.nat_rt.id
}


# db proxy security grouop
resource "aws_security_group" "db_sg" {
  name        = "metro_db_proxy_sg"
  vpc_id = aws_vpc.metro-vpc.id
  ingress {
    from_port   = 5432
    to_port     = 5432
    protocol    = "tcp"
    cidr_blocks = [aws_vpc.metro-vpc.cidr_block]
  }

  ingress {
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [aws_security_group.bastion_sg.id]
    description     = "PostgreSQL from bastion"
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
    description = "Allow all outbound"
  }
}

# Create dedicated role for DB Proxy
resource "aws_iam_role" "db_proxy_role" {
  name = "db-proxy-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = "sts:AssumeRole"
        Effect = "Allow"
        Principal = {
          Service = "rds.amazonaws.com"
        }
      }
    ]
  })
}

resource "aws_iam_role_policy" "db_proxy_secrets_policy" {
  name = "db-proxy-secrets-policy"
  role = aws_iam_role.db_proxy_role.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "secretsmanager:GetSecretValue"
        ]
        Resource = aws_secretsmanager_secret.metro_db_credentials.arn
      }
    ]
  })
}

# The following resource blocks are required to tie the proxy to the RDS instance
resource "aws_db_proxy" "metro_db_proxy" {
  name                   = "metro-db-proxy"
  debug_logging          = true
  engine_family          = "POSTGRESQL"
  require_tls            = true
  role_arn               = aws_iam_role.db_proxy_role.arn
  vpc_security_group_ids = [aws_security_group.db_sg.id]
  vpc_subnet_ids         = [aws_subnet.private_subnet_1.id, aws_subnet.private_subnet_2.id]

  auth {
    auth_scheme = "SECRETS"
    description = "example"
    iam_auth    = "DISABLED"
    secret_arn = aws_secretsmanager_secret.metro_db_credentials.arn

  }

  tags = {
    Name = "basic db proxy"

  }
}

# VPC endpoint for Secrets Manager needed for RDS Proxy authentication
resource "aws_vpc_endpoint" "metro_vpc_endpoint" {
  vpc_id       = aws_vpc.metro-vpc.id
  subnet_ids = [aws_subnet.private_subnet_1.id, aws_subnet.private_subnet_2.id]
  service_name = "com.amazonaws.us-east-2.secretsmanager"
  vpc_endpoint_type = "Interface"

  security_group_ids = [aws_security_group.lambda_sg.id, aws_security_group.db_sg.id]

  private_dns_enabled = true
}

# Secrets Manager secret to store the RDS instance password
resource "aws_secretsmanager_secret" "metro_db_credentials" {
  name = "metro_db_secret"
  description = "Credentials for London Metro RDS instance"
}

resource "aws_db_proxy_default_target_group" "metro_db_proxy_target_group" {
  db_proxy_name = aws_db_proxy.metro_db_proxy.name

  connection_pool_config {
    max_connections_percent       = 100
    max_idle_connections_percent  = 50
    connection_borrow_timeout     = 120
    session_pinning_filters       = []
  }

  depends_on = [aws_db_instance.london_metro_db]
}

resource "aws_db_proxy_target" "metro_db_proxy_target" {
  db_proxy_name     = aws_db_proxy.metro_db_proxy.name
  target_group_name = aws_db_proxy_default_target_group.metro_db_proxy_target_group.name
  db_instance_identifier = aws_db_instance.london_metro_db.identifier
}

resource "aws_security_group" "bastion_sg" {
  name       = "metro_bastion_security_group"
  vpc_id     = aws_vpc.metro-vpc.id
  description = "Security group for Metro Bastion Host"

  ingress {
    from_port = 22
    to_port   = 22
    protocol  = "tcp"
    cidr_blocks = [var.bastion_allowed_ip_cidr]
  }

  egress {
    from_port = 0
    to_port = 0
    protocol = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
  
  tags = {
    Name = "metro-bastion-sg"
  }

}

data "aws_ami" "amazon_linux_2023" {
  most_recent = true

  owners = ["amazon"]
  filter {
    name   = "name"
    values = ["al2023-ami-*-x86_64"]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }

  filter {
    name = "architecture"
    values = ["x86_64"]
  }
}

resource "aws_instance" "bastion_host" {
  ami           = data.aws_ami.amazon_linux_2023.id
  instance_type = "t2.micro"
  key_name      = var.bastion_key_pair_name
  subnet_id     = aws_subnet.subnet-1.id

  vpc_security_group_ids = [aws_security_group.bastion_sg.id]
  associate_public_ip_address = true

  tags = {
    Name = "metro-bastion-host"
  }
}