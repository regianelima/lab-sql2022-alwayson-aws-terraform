data "aws_ssm_parameter" "windows_2022" {
  name = "/aws/service/ami-windows-latest/Windows_Server-2022-English-Full-Base"
}

resource "aws_s3_object" "setup_sql_node" {
  bucket = aws_s3_bucket.scripts.id
  key    = "setup-sql-node.ps1"
  source = "${path.module}/scripts/setup-sql-node.ps1"
  etag   = filemd5("${path.module}/scripts/setup-sql-node.ps1")
}

locals {
  sql_nodes = {
    sql01 = {
      subnet_id   = aws_subnet.az1.id
      private_ip  = var.sql01_private_ip
      cluster_ip  = var.cluster_ip_az1
      listener_ip = var.listener_ip_az1
    }
    sql02 = {
      subnet_id   = aws_subnet.az2.id
      private_ip  = var.sql02_private_ip
      cluster_ip  = var.cluster_ip_az2
      listener_ip = var.listener_ip_az2
    }
  }

  sql_node_config_b64 = base64encode(jsonencode({
    dnsSuffix       = var.dns_suffix
    adminUsername   = var.admin_username
    adminPassword   = var.admin_password
    sqlSaPassword   = var.sql_sa_password
    sqlCertPassword = var.sql_cert_password
  }))
}

resource "aws_instance" "sql" {
  for_each = local.sql_nodes

  ami                         = data.aws_ssm_parameter.windows_2022.value
  instance_type               = var.sql_instance_type
  subnet_id                   = each.value.subnet_id
  private_ip                  = each.value.private_ip
  secondary_private_ips       = [each.value.cluster_ip, each.value.listener_ip]
  vpc_security_group_ids      = [aws_security_group.alwayson.id]
  iam_instance_profile        = aws_iam_instance_profile.ec2_ssm.name
  associate_public_ip_address = true

  root_block_device {
    volume_type           = "gp3"
    volume_size           = 60
    delete_on_termination = true
  }

  ebs_block_device {
    device_name           = "/dev/xvdf"
    volume_type           = "gp3"
    volume_size           = 64
    delete_on_termination = true
  }

  user_data = <<-EOF
    <powershell>
    $ErrorActionPreference = "Stop"
    $logDir = "C:\LabScripts"
    New-Item -Path $logDir -ItemType Directory -Force | Out-Null
    Start-Transcript -Path "$logDir\userdata-${each.key}.log" -Append

    try {
        # 1. Cria administrador local identico nos dois nos (exigido pelo Workgroup WSFC)
        $secPwd = ConvertTo-SecureString "${var.admin_password}" -AsPlainText -Force
        if (-not (Get-LocalUser -Name "${var.admin_username}" -ErrorAction SilentlyContinue)) {
            New-LocalUser -Name "${var.admin_username}" -Password $secPwd -PasswordNeverExpires:$true -AccountNeverExpires | Out-Null
            Add-LocalGroupMember -Group "Administrators" -Member "${var.admin_username}"
        }

        # 2. Habilita administracao remota com conta local em Workgroup (LocalAccountTokenFilterPolicy = 1)
        Set-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System" -Name "LocalAccountTokenFilterPolicy" -Value 1 -Type DWord

        # 3. Configura sufixo DNS primario identico (sqllab.local) nos dois nos
        Set-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters" -Name "NV Domain" -Value "${var.dns_suffix}"
        Set-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters" -Name "Domain" -Value "${var.dns_suffix}"
        Set-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters" -Name "SyncDomainWithMembership" -Value 0 -Type DWord

        # 4. Popula arquivo hosts com os dois nos, Cluster Multi-Subnet e Listener Multi-Subnet
        $hostsPath = "$env:SystemRoot\System32\drivers\etc\hosts"
        $hostsEntries = @"

# SQL Server 2022 Always On Workgroup Lab (AWS Multi-AZ)
${var.sql01_private_ip} sql01 sql01.${var.dns_suffix}
${var.sql02_private_ip} sql02 sql02.${var.dns_suffix}
${var.cluster_ip_az1} clusql01 clusql01.${var.dns_suffix}
${var.cluster_ip_az2} clusql01 clusql01.${var.dns_suffix}
${var.listener_ip_az1} ag-listener ag-listener.${var.dns_suffix}
${var.listener_ip_az2} ag-listener ag-listener.${var.dns_suffix}
"@
        Add-Content -Path $hostsPath -Value $hostsEntries -Encoding ASCII

        # 5. Instala Failover-Clustering antes do reboot de renomeacao (1 unico reboot cobre tudo)
        Write-Host "Instalando Failover-Clustering e ferramentas RSAT..."
        Install-WindowsFeature -Name Failover-Clustering, RSAT-Clustering-PowerShell, RSAT-Clustering-Mgmt -IncludeManagementTools | Out-Null

        # 6. Salva configuracao e baixa setup-sql-node.ps1 do S3 privado
        $json = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String("${local.sql_node_config_b64}"))
        Set-Content -Path "$logDir\node-config.json" -Value $json -Encoding UTF8

        Import-Module AWSPowerShell -ErrorAction SilentlyContinue
        $downloaded = $false
        for ($i = 0; $i -lt 12; $i++) {
            try {
                Read-S3Object -BucketName "${aws_s3_bucket.scripts.bucket}" -Key "${aws_s3_object.setup_sql_node.key}" -File "$logDir\setup-sql-node.ps1" -Region "${var.aws_region}" | Out-Null
                $downloaded = $true
                break
            } catch {
                Write-Host "Aguardando credencial IAM/S3 ($($i+1)/12): $($_.Exception.Message)"
                Start-Sleep -Seconds 10
            }
        }
        if (-not $downloaded) { throw "Falha ao baixar setup-sql-node.ps1 do S3." }

        # 7. Registra tarefa de boot para instalar SQL Server 2022 Developer apos renomear o host
        $action    = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$logDir\setup-sql-node.ps1`""
        $trigger   = New-ScheduledTaskTrigger -AtStartup
        $principal = New-ScheduledTaskPrincipal -UserId "NT AUTHORITY\SYSTEM" -LogonType ServiceAccount -RunLevel Highest
        Register-ScheduledTask -TaskName "LabSqlNodeSetup" -Action $action -Trigger $trigger -Principal $principal -Force | Out-Null

        Write-Host "Renomeando instancia para ${each.key} e reiniciando..."
        Rename-Computer -NewName "${each.key}" -Force -Restart
    }
    finally {
        Stop-Transcript
    }
    </powershell>
  EOF

  depends_on = [
    aws_s3_object.setup_sql_node,
    aws_iam_role_policy_attachment.ssm_core,
    aws_iam_role_policy.s3_scripts_read,
    aws_route_table_association.az1,
    aws_route_table_association.az2
  ]

  tags = {
    Name = each.key
  }
}

resource "aws_eip" "sql" {
  for_each = local.sql_nodes

  domain                    = "vpc"
  instance                  = aws_instance.sql[each.key].id
  associate_with_private_ip = each.value.private_ip

  tags = {
    Name = "eip-${each.key}"
  }
}

