terraform {
  backend "local" {}
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 5.0" }
  }
}

provider "aws" { region = "eu-central-1" }

variable "stage"   { type = string, default = "prod" }
variable "tenants" { type = list(string), default = ["mediamarkt", "partner-x"] }

resource "aws_iam_role" "lambda_role" {
  name               = "llm-gateway-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17",
    Statement = [{
      Effect = "Allow",
      Principal = { Service = "lambda.amazonaws.com" },
      Action   = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "lambda_policy" {
  name = "llm-gateway-inline"
  role = aws_iam_role.lambda_role.id
  policy = jsonencode({
    Version = "2012-10-17",
    Statement = [
      { Effect = "Allow", Action = "logs:*",          Resource = "*" },
      { Effect = "Allow", Action = "dynamodb:*",      Resource = "*" },
      { Effect = "Allow", Action = "secretsmanager:*", Resource = "*" }
    ]
  })
}

resource "aws_lambda_function" "gateway" {
  function_name = "llm-gateway"
  role          = aws_iam_role.lambda_role.arn
  runtime       = "nodejs18.x"
  handler       = "index.handler"
  filename      = "${path.module}/dummy.zip"
  timeout       = 60
  memory_size   = 1024

  environment {
    variables = {
      STAGE          = var.stage
      OPENAI_API_KEY = "sk-live-REDACTED"
      BEDROCK_MODEL  = "anthropic.claude-3-haiku"
      PROMPT_VERSION = "v1"
      TENANCY_MODE   = "multi"
    }
  }
}

resource "aws_api_gateway_rest_api" "api" {
  name = "llm-gateway"
}

resource "aws_api_gateway_resource" "v1" {
  rest_api_id = aws_api_gateway_rest_api.api.id
  parent_id   = aws_api_gateway_rest_api.api.root_resource_id
  path_part   = "v1"
}

resource "aws_api_gateway_resource" "inference" {
  rest_api_id = aws_api_gateway_rest_api.api.id
  parent_id   = aws_api_gateway_resource.v1.id
  path_part   = "inference"
}

resource "aws_api_gateway_method" "post" {
  rest_api_id      = aws_api_gateway_rest_api.api.id
  resource_id      = aws_api_gateway_resource.inference.id
  http_method      = "POST"
  authorization    = "NONE"
  api_key_required = false
}

resource "aws_api_gateway_integration" "post_integration" {
  rest_api_id             = aws_api_gateway_rest_api.api.id
  resource_id             = aws_api_gateway_resource.inference.id
  http_method             = aws_api_gateway_method.post.http_method
  type                    = "AWS_PROXY"
  integration_http_method = "POST"
  uri                     = aws_lambda_function.gateway.invoke_arn
}

resource "aws_lambda_permission" "apigw_invoke" {
  statement_id  = "AllowAPIGatewayInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.gateway.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_api_gateway_rest_api.api.execution_arn}/*/*"
}

resource "aws_api_gateway_deployment" "deploy" {
  rest_api_id = aws_api_gateway_rest_api.api.id
  triggers    = { redeploy = timestamp() }
  lifecycle { create_before_destroy = true }
}

resource "aws_api_gateway_stage" "stage" {
  rest_api_id   = aws_api_gateway_rest_api.api.id
  deployment_id = aws_api_gateway_deployment.deploy.id
  stage_name    = var.stage
}

resource "aws_dynamodb_table" "rag_cache" {
  name         = "rag-cache"
  billing_mode = "PROVISIONED"
  read_capacity  = 5
  write_capacity = 5
  hash_key     = "pk"
  range_key    = "sk"
  attribute { name = "pk"; type = "S" }
  attribute { name = "sk"; type = "S" }
}

output "api_url" {
  value = "${aws_api_gateway_rest_api.api.execution_arn}/${var.stage}"
}
