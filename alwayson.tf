resource "aws_s3_object" "setup_alwayson" {
  bucket = aws_s3_bucket.scripts.id
  key    = "setup-alwayson.ps1"
  source = "${path.module}/scripts/setup-alwayson.ps1"
  etag   = filemd5("${path.module}/scripts/setup-alwayson.ps1")
}

locals {
  cluster_name       = "clusql01"
  ag_name            = "AG-SQLLAB"
  listener_name      = "ag-listener"
  test_database_name = "LabAlwaysOnDB"

  alwayson_config_b64 = base64encode(jsonencode({
    dnsSuffix        = var.dns_suffix
    adminUsername    = var.admin_username
    adminPassword    = var.admin_password
    sqlSaPassword    = var.sql_sa_password
    sqlCertPassword  = var.sql_cert_password
    node1Name        = "sql01"
    node2Name        = "sql02"
    clusterName      = local.cluster_name
    clusterIpAz1     = var.cluster_ip_az1
    clusterIpAz2     = var.cluster_ip_az2
    agName           = local.ag_name
    listenerName     = local.listener_name
    listenerIpAz1    = var.listener_ip_az1
    listenerIpAz2    = var.listener_ip_az2
    testDatabaseName = local.test_database_name
  }))
}

# Executa via AWS Systems Manager (SSM) a configuração completa do Workgroup WSFC + Certificados + Always On + Multi-Subnet Listener em sql01
resource "aws_ssm_association" "setup_alwayson" {
  name             = "AWS-RunPowerShellScript"
  association_name = "lab-setup-alwayson-${random_string.bucket_suffix.result}"

  targets {
    key    = "InstanceIds"
    values = [aws_instance.sql["sql01"].id]
  }

  parameters = {
    executionTimeout = "3600"
    commands = join("\n", [
      "$ErrorActionPreference = 'Stop'",
      "New-Item -Path 'C:\\LabScripts' -ItemType Directory -Force | Out-Null",
      "Import-Module AWSPowerShell -ErrorAction SilentlyContinue",
      "Read-S3Object -BucketName '${aws_s3_bucket.scripts.bucket}' -Key '${aws_s3_object.setup_alwayson.key}' -File 'C:\\LabScripts\\setup-alwayson.ps1' -Region '${var.aws_region}' | Out-Null",
      "& 'C:\\LabScripts\\setup-alwayson.ps1' -ConfigBase64 '${local.alwayson_config_b64}'"
    ])
  }

  depends_on = [
    aws_s3_object.setup_alwayson,
    aws_instance.sql,
    aws_eip.sql
  ]
}
