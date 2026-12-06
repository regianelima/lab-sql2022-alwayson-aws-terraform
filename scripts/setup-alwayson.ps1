param(
    [Parameter(Mandatory = $true)]
    [string]$ConfigBase64
)

$ErrorActionPreference = "Stop"

$logDir = "C:\LabScripts"
New-Item -Path $logDir -ItemType Directory -Force | Out-Null
Start-Transcript -Path "$logDir\setup-alwayson-wrapper.log" -Append

try {
    $json = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($ConfigBase64))
    $cfg  = $json | ConvertFrom-Json

    $cfgFile    = Join-Path $logDir "alwayson-config.json"
    $workerPath = Join-Path $logDir "alwayson-worker.ps1"
    $workerLog  = Join-Path $logDir "alwayson-worker.log"
    Set-Content -Path $cfgFile -Value $json -Encoding UTF8

    $workerScript = @'
$ErrorActionPreference = "Stop"
$logDir = "C:\LabScripts"
Start-Transcript -Path "$logDir\alwayson-worker.log" -Force

try {
    $cfgFile = Join-Path $logDir "alwayson-config.json"
    $cfg     = Get-Content -Path $cfgFile -Raw -Encoding UTF8 | ConvertFrom-Json

    $dnsSuffix     = $cfg.dnsSuffix
    $adminUser     = $cfg.adminUsername
    $adminPwd      = $cfg.adminPassword
    $saPwd         = $cfg.sqlSaPassword
    $certPwd       = $cfg.sqlCertPassword
    $certPwdSql    = $certPwd.Replace("'", "''")
    $node1         = $cfg.node1Name
    $node2         = $cfg.node2Name
    $node1Fqdn     = "$node1.$dnsSuffix"
    $node2Fqdn     = "$node2.$dnsSuffix"
    $clusterName   = $cfg.clusterName
    $clusterIpAz1  = $cfg.clusterIpAz1
    $clusterIpAz2  = $cfg.clusterIpAz2
    $agName        = $cfg.agName
    $listenerName  = $cfg.listenerName
    $listenerIpAz1 = $cfg.listenerIpAz1
    $listenerIpAz2 = $cfg.listenerIpAz2
    $testDb        = $cfg.testDatabaseName

    $secAdminPwd = ConvertTo-SecureString $adminPwd -AsPlainText -Force
    $remCred     = New-Object System.Management.Automation.PSCredential("$node2\$adminUser", $secAdminPwd)

    # 1. Aguardar ambos os nós finalizarem a instalação do SQL Server 2022 Developer
    Write-Host "1. Aguardando nós $node1 e $node2 ficarem prontos..."
    $nodesReady = $false
    for ($i = 0; $i -lt 60; $i++) {
        $n1Ready = Test-Path "C:\LabScripts\sql-node-ready.txt"
        $n2Ready = $false
        $n2Sql   = (Test-NetConnection -ComputerName $node2Fqdn -Port 1433 -WarningAction SilentlyContinue).TcpTestSucceeded
        if ($n2Sql) {
            try {
                $n2Ready = Invoke-Command -ComputerName $node2Fqdn -Credential $remCred -ScriptBlock { Test-Path "C:\LabScripts\sql-node-ready.txt" } -ErrorAction Stop
            } catch {}
        }
        if ($n1Ready -and $n2Ready -and $n2Sql) {
            $nodesReady = $true
            break
        }
        Write-Host "Tentativa $($i+1)/60: n1Ready=$n1Ready, n2Ready=$n2Ready, n2Sql=$n2Sql"
        Start-Sleep -Seconds 20
    }
    if (-not $nodesReady) {
        throw "Nós SQL ($node1 / $node2) não ficaram prontos dentro do tempo limite."
    }

    # 2. Criar Workgroup / Domain-Independent WSFC Multi-Subnet (sem Active Directory)
    Write-Host "2. Verificando/Criando Workgroup WSFC '$clusterName' ($clusterIpAz1, $clusterIpAz2)..."
    Import-Module FailoverClusters
    $cluster = Get-Cluster -ErrorAction SilentlyContinue
    if (-not $cluster) {
        New-Cluster `
            -Name $clusterName `
            -Node $node1Fqdn, $node2Fqdn `
            -AdministrativeAccessPoint DNS `
            -StaticAddress $clusterIpAz1, $clusterIpAz2 `
            -NoStorage | Out-Null
        Write-Host "Workgroup WSFC '$clusterName' criado com sucesso!"
        Start-Sleep -Seconds 15
    } else {
        Write-Host "Cluster '$($cluster.Name)' já existe."
    }

    # 3. Habilitar Always On (HADR) nos dois nós SQL
    Write-Host "3. Habilitando Always On (HADR) em $node1 e $node2..."
    Import-Module SqlServer -DisableNameChecking

    $hadr1 = (Invoke-Sqlcmd -ServerInstance "localhost" -Username "sa" -Password $saPwd -TrustServerCertificate -Query "SELECT CAST(SERVERPROPERTY('IsHadrEnabled') AS INT) AS V").V
    if ($hadr1 -ne 1) {
        Enable-SqlAlwaysOn -ServerInstance "localhost" -Force
        Start-Sleep -Seconds 8
        Start-Service -Name "MSSQLSERVER" -ErrorAction SilentlyContinue
        Start-Service -Name "SQLSERVERAGENT" -ErrorAction SilentlyContinue
    }

    $hadr2 = (Invoke-Sqlcmd -ServerInstance $node2Fqdn -Username "sa" -Password $saPwd -TrustServerCertificate -Query "SELECT CAST(SERVERPROPERTY('IsHadrEnabled') AS INT) AS V").V
    if ($hadr2 -ne 1) {
        Invoke-Command -ComputerName $node2Fqdn -Credential $remCred -ScriptBlock {
            Import-Module SqlServer -DisableNameChecking
            Enable-SqlAlwaysOn -ServerInstance "localhost" -Force
            Start-Sleep -Seconds 8
            Start-Service -Name "MSSQLSERVER" -ErrorAction SilentlyContinue
            Start-Service -Name "SQLSERVERAGENT" -ErrorAction SilentlyContinue
        }
    }
    Write-Host "HADR habilitado em $node1 e $node2."

    # 4. Criar Master Key, Certificados X.509 e Endpoints TCP 5022 nos dois nós
    Write-Host "4. Configurando Certificados X.509 e Hadr_endpoint (porta 5022) nos dois nós..."
    New-Item -Path "C:\LabCerts" -ItemType Directory -Force | Out-Null

    $sqlCertNode1 = @"
USE master;
IF NOT EXISTS (SELECT 1 FROM sys.symmetric_keys WHERE name = N'##MS_DatabaseMasterKey##')
    CREATE MASTER KEY ENCRYPTION BY PASSWORD = N'$certPwdSql';
IF NOT EXISTS (SELECT 1 FROM sys.certificates WHERE name = N'sql01_cert')
    CREATE CERTIFICATE [sql01_cert] WITH SUBJECT = N'sql01 Always On Endpoint Certificate', EXPIRY_DATE = '2035-01-01';
BACKUP CERTIFICATE [sql01_cert] TO FILE = N'C:\LabCerts\sql01_cert.cer';
IF NOT EXISTS (SELECT 1 FROM sys.endpoints WHERE name = N'Hadr_endpoint')
BEGIN
    CREATE ENDPOINT [Hadr_endpoint]
        STATE = STARTED
        AS TCP (LISTENER_PORT = 5022, LISTENER_IP = ALL)
        FOR DATA_MIRRORING (
            ROLE = ALL,
            AUTHENTICATION = CERTIFICATE [sql01_cert],
            ENCRYPTION = REQUIRED ALGORITHM AES
        );
END
ELSE
    ALTER ENDPOINT [Hadr_endpoint] STATE = STARTED;
"@
    Remove-Item -Path "C:\LabCerts\sql01_cert.cer" -Force -ErrorAction SilentlyContinue
    Invoke-Sqlcmd -ServerInstance "localhost" -Username "sa" -Password $saPwd -TrustServerCertificate -Query $sqlCertNode1

    $sqlCertNode2 = @"
USE master;
IF NOT EXISTS (SELECT 1 FROM sys.symmetric_keys WHERE name = N'##MS_DatabaseMasterKey##')
    CREATE MASTER KEY ENCRYPTION BY PASSWORD = N'$certPwdSql';
IF NOT EXISTS (SELECT 1 FROM sys.certificates WHERE name = N'sql02_cert')
    CREATE CERTIFICATE [sql02_cert] WITH SUBJECT = N'sql02 Always On Endpoint Certificate', EXPIRY_DATE = '2035-01-01';
BACKUP CERTIFICATE [sql02_cert] TO FILE = N'C:\LabCerts\sql02_cert.cer';
IF NOT EXISTS (SELECT 1 FROM sys.endpoints WHERE name = N'Hadr_endpoint')
BEGIN
    CREATE ENDPOINT [Hadr_endpoint]
        STATE = STARTED
        AS TCP (LISTENER_PORT = 5022, LISTENER_IP = ALL)
        FOR DATA_MIRRORING (
            ROLE = ALL,
            AUTHENTICATION = CERTIFICATE [sql02_cert],
            ENCRYPTION = REQUIRED ALGORITHM AES
        );
END
ELSE
    ALTER ENDPOINT [Hadr_endpoint] STATE = STARTED;
"@
    Invoke-Command -ComputerName $node2Fqdn -Credential $remCred -ScriptBlock {
        New-Item -Path "C:\LabCerts" -ItemType Directory -Force | Out-Null
        Remove-Item -Path "C:\LabCerts\sql02_cert.cer" -Force -ErrorAction SilentlyContinue
    }
    Invoke-Sqlcmd -ServerInstance $node2Fqdn -Username "sa" -Password $saPwd -TrustServerCertificate -Query $sqlCertNode2

    # Troca os arquivos .cer entre sql01 e sql02 via WinRM (sem depender de SMB)
    Write-Host "Trocando certificados públicos (.cer) entre $node1 e $node2..."
    $cert1Bytes = [System.IO.File]::ReadAllBytes("C:\LabCerts\sql01_cert.cer")
    $cert2Bytes = Invoke-Command -ComputerName $node2Fqdn -Credential $remCred -ScriptBlock {
        [System.IO.File]::ReadAllBytes("C:\LabCerts\sql02_cert.cer")
    }
    [System.IO.File]::WriteAllBytes("C:\LabCerts\sql02_cert.cer", $cert2Bytes)
    Invoke-Command -ComputerName $node2Fqdn -Credential $remCred -ArgumentList (,$cert1Bytes) -ScriptBlock {
        param([byte[]]$bytes)
        [System.IO.File]::WriteAllBytes("C:\LabCerts\sql01_cert.cer", $bytes)
    }

    # Importa certificado do parceiro e concede CONNECT no Hadr_endpoint em ambos os nós
    $trustNode2OnNode1 = @"
USE master;
IF NOT EXISTS (SELECT 1 FROM sys.server_principals WHERE name = N'sql02_login')
    CREATE LOGIN [sql02_login] WITH PASSWORD = N'$certPwdSql';
IF NOT EXISTS (SELECT 1 FROM sys.database_principals WHERE name = N'sql02_user')
    CREATE USER [sql02_user] FOR LOGIN [sql02_login];
IF NOT EXISTS (SELECT 1 FROM sys.certificates WHERE name = N'sql02_cert')
    CREATE CERTIFICATE [sql02_cert] AUTHORIZATION [sql02_user] FROM FILE = N'C:\LabCerts\sql02_cert.cer';
GRANT CONNECT ON ENDPOINT::[Hadr_endpoint] TO [sql02_login];
IF EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = N'AlwaysOn_health')
BEGIN
    ALTER EVENT SESSION [AlwaysOn_health] ON SERVER WITH (STARTUP_STATE = ON);
    IF NOT EXISTS (SELECT 1 FROM sys.dm_xe_sessions WHERE name = N'AlwaysOn_health')
        ALTER EVENT SESSION [AlwaysOn_health] ON SERVER STATE = START;
END
"@
    Invoke-Sqlcmd -ServerInstance "localhost" -Username "sa" -Password $saPwd -TrustServerCertificate -Query $trustNode2OnNode1

    $trustNode1OnNode2 = @"
USE master;
IF NOT EXISTS (SELECT 1 FROM sys.server_principals WHERE name = N'sql01_login')
    CREATE LOGIN [sql01_login] WITH PASSWORD = N'$certPwdSql';
IF NOT EXISTS (SELECT 1 FROM sys.database_principals WHERE name = N'sql01_user')
    CREATE USER [sql01_user] FOR LOGIN [sql01_login];
IF NOT EXISTS (SELECT 1 FROM sys.certificates WHERE name = N'sql01_cert')
    CREATE CERTIFICATE [sql01_cert] AUTHORIZATION [sql01_user] FROM FILE = N'C:\LabCerts\sql01_cert.cer';
GRANT CONNECT ON ENDPOINT::[Hadr_endpoint] TO [sql01_login];
IF EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = N'AlwaysOn_health')
BEGIN
    ALTER EVENT SESSION [AlwaysOn_health] ON SERVER WITH (STARTUP_STATE = ON);
    IF NOT EXISTS (SELECT 1 FROM sys.dm_xe_sessions WHERE name = N'AlwaysOn_health')
        ALTER EVENT SESSION [AlwaysOn_health] ON SERVER STATE = START;
END
"@
    Invoke-Sqlcmd -ServerInstance $node2Fqdn -Username "sa" -Password $saPwd -TrustServerCertificate -Query $trustNode1OnNode2
    Write-Host "Certificados X.509 importados e endpoints 5022 autorizados nos dois nós."

    # 5. Criar banco de teste LabAlwaysOnDB em sql01 (Full Recovery + backup inicial)
    Write-Host "5. Preparando banco de teste '$testDb' em $node1..."
    $dbSql = @"
IF DB_ID(N'$testDb') IS NULL
BEGIN
    CREATE DATABASE [$testDb]
    ON PRIMARY (NAME = N'${testDb}_Data', FILENAME = N'F:\SQLData\${testDb}.mdf', SIZE = 64MB, FILEGROWTH = 32MB)
    LOG ON (NAME = N'${testDb}_Log', FILENAME = N'F:\SQLLog\${testDb}_log.ldf', SIZE = 32MB, FILEGROWTH = 16MB);
END
ALTER DATABASE [$testDb] SET RECOVERY FULL;
GO
USE [$testDb];
IF OBJECT_ID(N'dbo.LabStatus', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.LabStatus (
        Id INT IDENTITY(1,1) PRIMARY KEY,
        CriadoEm DATETIME2 NOT NULL DEFAULT SYSUTCDATETIME(),
        ServidorOrigem SYSNAME NOT NULL DEFAULT @@SERVERNAME,
        Mensagem NVARCHAR(200) NOT NULL
    );
    INSERT INTO dbo.LabStatus (Mensagem) VALUES (N'Banco inicializado pelo Terraform AWS Multi-AZ Always On');
END
GO
BACKUP DATABASE [$testDb] TO DISK = N'F:\SQLBackup\${testDb}_init.bak' WITH INIT, COMPRESSION;
"@
    Invoke-Sqlcmd -ServerInstance "localhost" -Username "sa" -Password $saPwd -TrustServerCertificate -Query $dbSql

    # 6. Criar Availability Group AG-SQLLAB com Automatic Seeding + Synchronous Commit
    Write-Host "6. Criando Availability Group '$agName'..."
    $agExists = (Invoke-Sqlcmd -ServerInstance "localhost" -Username "sa" -Password $saPwd -TrustServerCertificate -Query "SELECT COUNT(*) AS C FROM sys.availability_groups WHERE name = N'$agName'").C
    if ($agExists -eq 0) {
        $createAgSql = @"
CREATE AVAILABILITY GROUP [$agName]
WITH (
    AUTOMATED_BACKUP_PREFERENCE = SECONDARY,
    DB_FAILOVER = ON,
    DTC_SUPPORT = NONE
)
FOR DATABASE [$testDb]
REPLICA ON
    N'$node1' WITH (
        ENDPOINT_URL = N'TCP://${node1Fqdn}:5022',
        FAILOVER_MODE = AUTOMATIC,
        AVAILABILITY_MODE = SYNCHRONOUS_COMMIT,
        BACKUP_PRIORITY = 50,
        SEEDING_MODE = AUTOMATIC,
        SECONDARY_ROLE(ALLOW_CONNECTIONS = ALL)
    ),
    N'$node2' WITH (
        ENDPOINT_URL = N'TCP://${node2Fqdn}:5022',
        FAILOVER_MODE = AUTOMATIC,
        AVAILABILITY_MODE = SYNCHRONOUS_COMMIT,
        BACKUP_PRIORITY = 50,
        SEEDING_MODE = AUTOMATIC,
        SECONDARY_ROLE(ALLOW_CONNECTIONS = ALL)
    );
"@
        Invoke-Sqlcmd -ServerInstance "localhost" -Username "sa" -Password $saPwd -TrustServerCertificate -Query $createAgSql
        Write-Host "Availability Group '$agName' criado em $node1."
    }

    Write-Host "Ingressando $node2 no Availability Group '$agName'..."
    $ag2Exists = (Invoke-Sqlcmd -ServerInstance $node2Fqdn -Username "sa" -Password $saPwd -TrustServerCertificate -Query "SELECT COUNT(*) AS C FROM sys.availability_groups WHERE name = N'$agName'").C
    if ($ag2Exists -eq 0) {
        $joinAgSql = @"
ALTER AVAILABILITY GROUP [$agName] JOIN;
ALTER AVAILABILITY GROUP [$agName] GRANT CREATE ANY DATABASE;
"@
        Invoke-Sqlcmd -ServerInstance $node2Fqdn -Username "sa" -Password $saPwd -TrustServerCertificate -Query $joinAgSql
        Write-Host "$node2 ingressado no AG com Automatic Seeding habilitado."
    }

    # 7. Criar Multi-Subnet Always On Listener (1 IP na AZ 1 + 1 IP na AZ 2 — nativo da AWS)
    Write-Host "7. Configurando Multi-Subnet Listener '$listenerName' ($listenerIpAz1 / $listenerIpAz2 : 1433)..."
    $listenerExists = (Invoke-Sqlcmd -ServerInstance "localhost" -Username "sa" -Password $saPwd -TrustServerCertificate -Query "SELECT COUNT(*) AS C FROM sys.availability_group_listeners WHERE dns_name = N'$listenerName'").C
    if ($listenerExists -eq 0) {
        $listenerSql = @"
ALTER AVAILABILITY GROUP [$agName]
ADD LISTENER N'$listenerName' (
    WITH IP (
        (N'$listenerIpAz1', N'255.255.255.0'),
        (N'$listenerIpAz2', N'255.255.255.0')
    ),
    PORT = 1433
);
"@
        Invoke-Sqlcmd -ServerInstance "localhost" -Username "sa" -Password $saPwd -TrustServerCertificate -Query $listenerSql
        Write-Host "Multi-Subnet Listener '$listenerName' criado com sucesso!"
    }

    # 8. Aguardar sincronização completa (SYNCHRONIZED nos dois nós)
    Write-Host "8. Aguardando sincronização do banco '$testDb' em ambas as réplicas..."
    $synced = $false
    for ($i = 0; $i -lt 30; $i++) {
        $syncCount = (Invoke-Sqlcmd -ServerInstance "localhost" -Username "sa" -Password $saPwd -TrustServerCertificate -Query "SELECT COUNT(*) AS C FROM sys.dm_hadr_database_replica_states WHERE synchronization_state_desc = N'SYNCHRONIZED'").C
        if ([int]$syncCount -ge 2) {
            $synced = $true
            break
        }
        Write-Host "Tentativa $($i+1)/30: réplicas SYNCHRONIZED = $syncCount (aguardando 2)..."
        Start-Sleep -Seconds 10
    }
    if (-not $synced) {
        throw "O banco '$testDb' não atingiu SYNCHRONIZED nas 2 réplicas dentro do tempo limite."
    }

    $statusRows = Invoke-Sqlcmd -ServerInstance "localhost" -Username "sa" -Password $saPwd -TrustServerCertificate -Query @"
SELECT ar.replica_server_name AS Node, ars.role_desc AS Role, ars.connected_state_desc AS Connected, drs.synchronization_state_desc AS SyncState, drs.synchronization_health_desc AS Health
FROM sys.availability_replicas ar
JOIN sys.dm_hadr_availability_replica_states ars ON ar.replica_id = ars.replica_id
JOIN sys.dm_hadr_database_replica_states drs ON ar.replica_id = drs.replica_id
ORDER BY ar.replica_server_name;
"@
    Write-Host "=== STATUS ALWAYS ON (AWS MULTI-AZ WORKGROUP) ==="
    $statusRows | Format-Table -AutoSize | Out-String | Write-Host

    Set-Content -Path (Join-Path $logDir "alwayson-ready.txt") -Value ("READY " + (Get-Date).ToString("o")) -Encoding UTF8
    Write-Host "Configuração completa do Always On Multi-AZ Workgroup concluída com sucesso!"
}
catch {
    Write-Host "ERRO FATAL NO WORKER ALWAYS ON: $($_.Exception.Message)"
    Write-Host $_.ScriptStackTrace
    throw
}
finally {
    Stop-Transcript
}
'@
    Set-Content -Path $workerPath -Value $workerScript -Encoding UTF8

    $taskName = "LabAlwaysOnSetup"
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue

    $runAsUser = "$env:COMPUTERNAME\$($cfg.adminUsername)"
    $action    = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$workerPath`""
    $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 45)

    Write-Host "Executando worker Always On como $runAsUser..."
    Register-ScheduledTask -TaskName $taskName -Action $action -User $runAsUser -Password $cfg.adminPassword -RunLevel Highest -Settings $settings -Force | Out-Null
    Start-ScheduledTask -TaskName $taskName

    for ($i = 0; $i -lt 240; $i++) {
        Start-Sleep -Seconds 5
        $t = Get-ScheduledTask -TaskName $taskName
        if ($t.State -ne "Running") { break }
    }

    $info = Get-ScheduledTaskInfo -TaskName $taskName
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
    Remove-Item -Path $cfgFile -Force -ErrorAction SilentlyContinue

    if (Test-Path $workerLog) {
        Write-Host "=== LOG DO WORKER ALWAYS ON ==="
        Get-Content -Path $workerLog -Tail 60 | ForEach-Object { Write-Host $_ }
    }

    if ($info.LastTaskResult -ne 0) {
        throw "Worker LabAlwaysOnSetup falhou com LastTaskResult=$($info.LastTaskResult). Veja $workerLog."
    }
    Write-Host "LabAlwaysOnSetup finalizado com sucesso (exit 0)."
}
finally {
    Stop-Transcript
}
