terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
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

# Lambda function
resource "aws_lambda_function" "london_gtfs_rt_feed" {
  filename         = "/Users/princeaker/Projects/realtime-la-metro/lambda/deployment_package.zip"
  function_name    = var.london_metro_function_name
  role             = aws_iam_role.london_metro_lambda_role.arn
  handler          = "lambda_function.lambda_handler"
  runtime = "python3.12"

  source_code_hash = filebase64sha256("/Users/princeaker/Projects/realtime-la-metro/lambda/deployment_package.zip")

  timeout = 30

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

