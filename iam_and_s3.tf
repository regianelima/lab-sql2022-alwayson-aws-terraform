resource "random_string" "bucket_suffix" {
  length  = 6
  upper   = false
  special = false
}

# Bucket S3 privado para hospedar os scripts PowerShell executados pelas instâncias EC2
resource "aws_s3_bucket" "scripts" {
  bucket        = "sqllab-alwayson-scripts-${random_string.bucket_suffix.result}"
  force_destroy = true

  tags = {
    Name = "sqllab-alwayson-scripts"
  }
}

resource "aws_s3_bucket_public_access_block" "scripts" {
  bucket                  = aws_s3_bucket.scripts.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# IAM Role + Instance Profile para AWS Systems Manager (SSM Run Command) e leitura do S3 privado
resource "aws_iam_role" "ec2_ssm" {
  name = "role-sql-alwayson-ec2-${random_string.bucket_suffix.result}"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = "sts:AssumeRole"
        Effect = "Allow"
        Principal = {
          Service = "ec2.amazonaws.com"
        }
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "ssm_core" {
  role       = aws_iam_role.ec2_ssm.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy" "s3_scripts_read" {
  name = "policy-s3-scripts-read"
  role = aws_iam_role.ec2_ssm.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "s3:GetObject",
          "s3:ListBucket"
        ]
        Resource = [
          aws_s3_bucket.scripts.arn,
          "${aws_s3_bucket.scripts.arn}/*"
        ]
      }
    ]
  })
}

resource "aws_iam_instance_profile" "ec2_ssm" {
  name = "prof-sql-alwayson-ec2-${random_string.bucket_suffix.result}"
  role = aws_iam_role.ec2_ssm.name
}

