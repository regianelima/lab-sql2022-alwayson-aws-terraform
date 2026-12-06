$ErrorActionPreference = "Stop"

$logDir = "C:\LabScripts"
New-Item -Path $logDir -ItemType Directory -Force | Out-Null
Start-Transcript -Path "$logDir\setup-sql-node.log" -Append

try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

    $cfgFile = Join-Path $logDir "node-config.json"
    if (-not (Test-Path $cfgFile)) {
        throw "Arquivo de configuração $cfgFile não encontrado."
    }
    $cfg = Get-Content -Path $cfgFile -Raw -Encoding UTF8 | ConvertFrom-Json

    # 1. Inicializar disco EBS dedicado (64 GB -> F:\ NTFS 64 KB)
    Write-Host "1. Verificando disco de dados dedicado (F:\)..."
    if (-not (Test-Path "F:\")) {
        $rawDisk = $null
        for ($i = 0; $i -lt 12; $i++) {
            $rawDisk = Get-Disk | Where-Object { $_.PartitionStyle -eq "RAW" } | Select-Object -First 1
            if ($rawDisk) { break }
            Start-Sleep -Seconds 5
        }
        if ($rawDisk) {
            if ($rawDisk.IsOffline) { Set-Disk -Number $rawDisk.Number -IsOffline $false }
            if ($rawDisk.IsReadOnly) { Set-Disk -Number $rawDisk.Number -IsReadOnly $false }
            Initialize-Disk -Number $rawDisk.Number -PartitionStyle GPT -PassThru |
                New-Partition -DriveLetter F -UseMaximumSize |
                Format-Volume -FileSystem NTFS -NewFileSystemLabel "SQLDATA" -AllocationUnitSize 65536 -Confirm:$false | Out-Null
            Write-Host "Disco F:\ inicializado e formatado com NTFS 64 KB."
        }
    }
    foreach ($dir in @("F:\SQLData", "F:\SQLLog", "F:\SQLBackup", "C:\LabCerts")) {
        if (-not (Test-Path $dir)) {
            New-Item -Path $dir -ItemType Directory -Force | Out-Null
        }
    }

    # 2. Firewall do Windows + WinRM para Workgroup WSFC dentro da VPC
    Write-Host "2. Configurando Firewall do Windows e WinRM..."
    $fwRules = @(
        @{ Name = "SQL-Server-1433";    Display = "SQL Server TCP 1433";         Proto = "TCP"; Port = 1433 },
        @{ Name = "SQL-AlwaysOn-5022";  Display = "SQL Always On Endpoint 5022"; Proto = "TCP"; Port = 5022 },
        @{ Name = "WSFC-TCP-3343";      Display = "WSFC Cluster TCP 3343";       Proto = "TCP"; Port = 3343 },
        @{ Name = "WSFC-UDP-3343";      Display = "WSFC Cluster UDP 3343";       Proto = "UDP"; Port = 3343 },
        @{ Name = "WSFC-RPC-135";       Display = "WSFC RPC 135";                Proto = "TCP"; Port = 135 },
        @{ Name = "WSFC-SMB-445";       Display = "WSFC SMB 445";                Proto = "TCP"; Port = 445 },
        @{ Name = "WSFC-WinRM-5985";    Display = "WinRM HTTP 5985";             Proto = "TCP"; Port = 5985 }
    )
    foreach ($r in $fwRules) {
        if (-not (Get-NetFirewallRule -Name $r.Name -ErrorAction SilentlyContinue)) {
            New-NetFirewallRule -Name $r.Name -DisplayName $r.Display -Direction Inbound -Action Allow -Protocol $r.Proto -LocalPort $r.Port | Out-Null
        }
    }
    if (-not (Get-NetFirewallRule -Name "Allow-ICMPv4-Lab" -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -Name "Allow-ICMPv4-Lab" -DisplayName "Allow ICMPv4 Echo" -Direction Inbound -Action Allow -Protocol ICMPv4 -IcmpType 8 | Out-Null
    }
    Enable-PSRemoting -Force -SkipNetworkProfileCheck | Out-Null
    Set-Item -Path WSMan:\localhost\Client\TrustedHosts -Value "*" -Force
    Restart-Service WinRM -Force

    # Garante Failover-Clustering instalado (já foi instalado antes do reboot, mas valida idempotência)
    if ((Get-WindowsFeature Failover-Clustering).InstallState -ne "Installed") {
        Install-WindowsFeature -Name Failover-Clustering, RSAT-Clustering-PowerShell, RSAT-Clustering-Mgmt -IncludeManagementTools | Out-Null
    }

    # 3. Instalar SQL Server 2022 Developer Edition silenciosamente (Mixed Mode + sa + TCP/IP + F:\)
    Write-Host "3. Verificando/Instalando SQL Server 2022 Developer Edition..."
    $sqlSvc = Get-Service -Name "MSSQLSERVER" -ErrorAction SilentlyContinue
    if (-not $sqlSvc) {
        $mediaDir   = "C:\SQLMedia"
        $extractDir = "C:\SQLMedia\Extracted"
        New-Item -Path $mediaDir -ItemType Directory -Force | Out-Null

        $isoPath = Join-Path $mediaDir "SQLServer2022-x64-ENU-Dev.iso"
        $isoUrl  = "https://download.microsoft.com/download/3/8/d/38de7036-2433-4207-8eae-06e247e17b25/SQLServer2022-x64-ENU-Dev.iso"

        Write-Host "Baixando ISO oficial do SQL Server 2022 Developer direto da Microsoft CDN..."
        if (-not (Test-Path $isoPath) -or (Get-Item $isoPath).Length -lt 1000000000) {
            & curl.exe -fsSL --retry 3 --retry-delay 5 -o $isoPath $isoUrl
            if ($LASTEXITCODE -ne 0 -or -not (Test-Path $isoPath)) {
                throw "Falha ao baixar ISO do SQL Server 2022 Developer via curl (exit=$LASTEXITCODE)."
            }
        }
        $isoFile = Get-Item $isoPath

        Write-Host "Montando ISO $($isoFile.Name) ($([math]::Round($isoFile.Length/1MB,0)) MB)..."
        $mount = Mount-DiskImage -ImagePath $isoFile.FullName -PassThru
        $driveLetter = ($mount | Get-Volume).DriveLetter
        if (-not $driveLetter) {
            Start-Sleep -Seconds 5
            $driveLetter = (Get-DiskImage -ImagePath $isoFile.FullName | Get-Volume).DriveLetter
        }
        $setupExe = "${driveLetter}:\setup.exe"
        $saPwd = $cfg.sqlSaPassword

        Write-Host "Executando instalação silenciosa do SQL Server 2022 Developer (Mixed Mode, sa habilitado, F:\)..."
        $installArgs = @(
            "/Q",
            "/ACTION=Install",
            "/FEATURES=SQLENGINE",
            "/INSTANCENAME=MSSQLSERVER",
            "/SECURITYMODE=SQL",
            "/SAPWD=`"$saPwd`"",
            "/SQLSYSADMINACCOUNTS=`"BUILTIN\Administrators`" `"NT AUTHORITY\SYSTEM`"",
            "/SQLSVCACCOUNT=`"NT Service\MSSQLSERVER`"",
            "/SQLSVCSTARTUPTYPE=Automatic",
            "/AGTSVCACCOUNT=`"NT Service\SQLSERVERAGENT`"",
            "/AGTSVCSTARTUPTYPE=Automatic",
            "/SQLUSERDBDIR=`"F:\SQLData`"",
            "/SQLUSERDBLOGDIR=`"F:\SQLLog`"",
            "/SQLBACKUPDIR=`"F:\SQLBackup`"",
            "/TCPENABLED=1",
            "/NPENABLED=0",
            "/UpdateEnabled=0",
            "/IACCEPTSQLSERVERLICENSETERMS"
        ) -join " "

        $instProc = Start-Process -FilePath $setupExe -ArgumentList $installArgs -Wait -PassThru
        Write-Host "setup.exe finalizado com ExitCode=$($instProc.ExitCode)"
        Dismount-DiskImage -ImagePath $isoFile.FullName -ErrorAction SilentlyContinue | Out-Null
        if ($instProc.ExitCode -notin @(0, 3010)) {
            throw "Instalação do SQL Server 2022 falhou com ExitCode=$($instProc.ExitCode). Consulte C:\Program Files\Microsoft SQL Server\160\Setup Bootstrap\Log\Summary.txt"
        }

        Remove-Item -Path $mediaDir -Recurse -Force -ErrorAction SilentlyContinue
    } else {
        Write-Host "SQL Server (MSSQLSERVER) já está instalado."
    }

    # Garante serviços SQL rodando
    Start-Service -Name "MSSQLSERVER" -ErrorAction SilentlyContinue
    Start-Service -Name "SQLSERVERAGENT" -ErrorAction SilentlyContinue

    # 4. Instalar módulo PowerShell SqlServer (fornece Invoke-Sqlcmd e Enable-SqlAlwaysOn)
    Write-Host "4. Instalando módulo PowerShell SqlServer..."
    if (-not (Get-Module -ListAvailable -Name SqlServer)) {
        Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force | Out-Null
        Set-PSRepository -Name PSGallery -InstallationPolicy Trusted
        Install-Module -Name SqlServer -Force -AllowClobber -Scope AllUsers
    }
    Import-Module SqlServer -DisableNameChecking

    # 5. Configurar memória máxima (5120 MB) e validar login sa em Mixed Mode
    Write-Host "5. Configurando max server memory (5120 MB) e validando sa..."
    $memSql = @"
EXEC sp_configure 'show advanced options', 1;
RECONFIGURE;
EXEC sp_configure 'max server memory (MB)', 5120;
RECONFIGURE;
"@
    Invoke-Sqlcmd -ServerInstance "localhost" -TrustServerCertificate -Query $memSql

    $saCheck = Invoke-Sqlcmd -ServerInstance "localhost" -Username "sa" -Password $cfg.sqlSaPassword -TrustServerCertificate `
        -Query "SELECT @@SERVERNAME AS ServerName, CAST(SERVERPROPERTY('Edition') AS NVARCHAR(128)) AS Edition, CAST(SERVERPROPERTY('ProductVersion') AS NVARCHAR(128)) AS ProductVersion, SUSER_SNAME() AS LoginName;"
    Write-Host "SA VALIDATION OK: $($saCheck.ServerName) | $($saCheck.Edition) | $($saCheck.ProductVersion) | Login=$($saCheck.LoginName)"

    # 6. Sinaliza nó pronto para Etapa 3 (Always On)
    Set-Content -Path (Join-Path $logDir "sql-node-ready.txt") -Value ("READY " + (Get-Date).ToString("o") + " | $($saCheck.ServerName) | $($saCheck.Edition) | $($saCheck.ProductVersion)") -Encoding UTF8
    Remove-Item -Path $cfgFile -Force -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName "LabSqlNodeSetup" -Confirm:$false -ErrorAction SilentlyContinue

    # 7. Instala SSMS em segundo plano para facilitar acesso via RDP
    Write-Host "7. Disparando instalação silenciosa do SSMS em segundo plano..."
    $ssmsScript = @'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$ssmsExe = "C:\LabScripts\SSMS-Setup-ENU.exe"
try {
    Invoke-WebRequest -Uri "https://aka.ms/ssmsfullsetup" -OutFile $ssmsExe -UseBasicParsing
    Start-Process -FilePath $ssmsExe -ArgumentList "/install /quiet /norestart" -Wait
    Remove-Item -Path $ssmsExe -Force -ErrorAction SilentlyContinue
    Set-Content -Path "C:\LabScripts\ssms-ready.txt" -Value ("SSMS READY " + (Get-Date).ToString("o")) -Encoding UTF8
} catch {
    Set-Content -Path "C:\LabScripts\ssms-error.txt" -Value $_.Exception.Message -Encoding UTF8
}
'@
    Set-Content -Path "$logDir\install-ssms.ps1" -Value $ssmsScript -Encoding UTF8
    Start-Process -FilePath "powershell.exe" -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$logDir\install-ssms.ps1`"" -WindowStyle Hidden

    Write-Host "Configuração do nó SQL Server concluída com sucesso!"
}
catch {
    Write-Host "ERRO FATAL EM setup-sql-node.ps1: $($_.Exception.Message)"
    Write-Host $_.ScriptStackTrace
    throw
}
finally {
    Stop-Transcript
}

