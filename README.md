# Laboratório SQL Server 2022 Always On Availability Groups na AWS com Terraform

Projeto de **Infraestrutura como Código (IaC)** em **Terraform** que provisiona, do zero e de forma 100% automatizada, um laboratório completo de **Alta Disponibilidade com SQL Server 2022 Developer em Always On Availability Groups Multi-AZ** na **Amazon Web Services (AWS)**.

Com um único `terraform apply`, toda a VPC Multi-AZ, Security Groups, IAM/SSM, S3 privado de scripts, 2 instâncias EC2 Windows Server 2022 (em **Availability Zones distintas**), **instalação silenciosa do SQL Server 2022 Developer**, **Workgroup / Domain-Independent WSFC**, **Certificados X.509** no endpoint TCP `5022`, **Availability Group sincronizado** e **Multi-Subnet Listener nativo da AWS** (sem necessidade de Load Balancer!) sobem prontos para uso. Ao finalizar os estudos, um único `terraform destroy` remove tudo e zera os custos.

> **Portfólio Multi-Cloud:** confira também a versão deste laboratório no **Microsoft Azure** (com Active Directory, Cloud Witness e Internal Load Balancer) em [lab-sql2022-alwayson-azure-terraform](https://github.com/regianelima/lab-sql2022-alwayson-azure-terraform).

---

## Arquitetura do ambiente

```mermaid
flowchart TB
    User["Sua Máquina (RDP / SSMS)<br/>Liberado somente para seu IP no Security Group"]

    subgraph AWS["Amazon Web Services — Região us-east-1"]
        subgraph VPC["VPC vpc-sql-alwayson (10.20.0.0/16) + Internet Gateway"]
            subgraph AZ1["Subnet snet-alwayson-az1 (10.20.1.0/24) — us-east-1a"]
                SQL1["sql01 — Réplica PRIMARY<br/>EC2 m7i-flex.large (2 vCPU / 8 GB RAM)<br/>SQL Server 2022 Developer | EBS gp3 F: 64 GB (64 KB)<br/>IP Primário: 10.20.1.11 (+ Elastic IP)<br/>IPs Secundários: .40 (WSFC) | .50 (Listener)"]
            end

            subgraph AZ2["Subnet snet-alwayson-az2 (10.20.2.0/24) — us-east-1b"]
                SQL2["sql02 — Réplica SECONDARY<br/>EC2 m7i-flex.large (2 vCPU / 8 GB RAM)<br/>SQL Server 2022 Developer | EBS gp3 F: 64 GB (64 KB)<br/>IP Primário: 10.20.2.12 (+ Elastic IP)<br/>IPs Secundários: .40 (WSFC) | .50 (Listener)"]
            end
        end

        S3["S3 Privado + IAM Role + AWS SSM<br/>Automação sem expor WinRM à internet"]
    end

    User -- "RDP 3389 / SQL 1433 (Mixed Mode + sa)" --> SQL1
    User -- "RDP 3389 / SQL 1433 (Mixed Mode + sa)" --> SQL2
    SQL1 <-- "Always On Sync (TCP 5022 + Certificados X.509)<br/>Workgroup WSFC clusql01 Multi-Subnet (.1.40 / .2.40)<br/>Multi-Subnet Listener ag-listener (.1.50 / .2.50)" --> SQL2
    S3 -. "Scripts + SSM Run Command" .-> SQL1
    S3 -. "Scripts" .-> SQL2
```

---

## Decisão de arquitetura: Workgroup (sem AD) vs Active Directory (e custos)

Este projeto usa intencionalmente o padrão oficial da Microsoft **Workgroup / Domain-Independent Windows Server Failover Cluster + Certificados X.509**. Entender essa escolha é fundamental para arquitetar SQL Server na nuvem:

| Critério | **Opção adotada: Windows sem AD** *(Workgroup WSFC + Certificados)* | **Alternativa 1: Windows com AD** *(Domain Controller + File Share Witness)* | **Alternativa 2: Linux + Pacemaker** *(SQL Server 2022 on Linux)* |
|---|---|---|---|
| **Instâncias / vCPUs** | **2× `m7i-flex.large`** (4 vCPUs totais) em **1 região** (`us-east-1a/1b`) | **3 instâncias** (2 SQL + 1 DC = **6 vCPUs** — exige aumento de cota ou 2 regiões com VPC Peering) | **2× `m7i-flex.large`** Linux (4 vCPUs totais) em **1 região** |
| **Compatibilidade AWS Free Plan** | **100% compatível** (cabe na cota inicial de 5 vCPUs e usa só instâncias `free-tier-eligible`) | Estoura a cota inicial de 5 vCPUs em 1 região (exige cota maior ou VPC Peering inter-região) | **100% compatível** (4/5 vCPUs) |
| **Custo aprox. ligado (`us-east-1`)** | **~US\$ 0,38 / hora** *(ou créditos do Free Plan)* | **~US\$ 0,55 / hora** *(~45% mais caro por conta da 3ª VM Windows + tráfego se multi-região)* | **~US\$ 0,19 / hora** *(metade do Windows — sem licença de SO)* |
| **Autenticação Endpoint 5022** | **Certificados X.509** (trocados automaticamente entre `sql01` e `sql02`) | Kerberos / Conta de serviço de domínio (`svc_sql`) | Certificados X.509 |
| **Autenticação SSMS / Apps** | **SQL Authentication (Mixed Mode / `sa`)** — conecta direto da sua máquina! | Windows Auth (Kerberos) e/ou Mixed Mode | SQL Authentication (`sa` / logins SQL) |
| **Quórum WSFC** | **Dynamic Quorum** (2 nós; failover planejado 100% funcional; para failover automático garantido em queda súbita, produção adiciona um 3º voto/Witness) | **3 votos** (2 nós + File Share Witness no `dc01` ou FSx) | Pacemaker + Witness/Stonith |
| **Experiência Windows + SSMS** | Sim (RDP + SSMS instalado nas VMs + conexão externa) | Sim | Gerenciamento via SSH/SSM + SSMS externo |

### Resumo prático da escolha
- **Quando escolher esta arquitetura (Workgroup + Certificados):** laboratórios de baixo custo, contas AWS Free Plan com limite de 5 vCPUs, ambientes DMZ/isolados sem Active Directory e estudos de autenticação por certificados no Always On.
- **Quando escolher a arquitetura com Active Directory (custo maior):** ambientes corporativos de produção que exigem **Kerberos**, DNS dinâmico gerenciado pelo AD e **3º voto de quórum (Witness)** para failover automático em falhas abruptas. *(Você pode ver essa implementação completa com AD no repositório irmão de Azure: [lab-sql2022-alwayson-azure-terraform](https://github.com/regianelima/lab-sql2022-alwayson-azure-terraform).)*

---

## O que este projeto cria automaticamente

### 1. Infraestrutura na AWS

| Componente | Nome / Endereço | Detalhes técnicos |
|---|---|---|
| **VPC** | `vpc-sql-alwayson` (`10.20.0.0/16`) | Com Internet Gateway e DNS hostnames habilitados |
| **Subnets Multi-AZ** | `10.20.1.0/24` (`us-east-1a`) e `10.20.2.0/24` (`us-east-1b`) | Alta disponibilidade real entre Availability Zones |
| **Security Group** | `sql-alwayson-sg` | Libera RDP (`3389`) e SQL (`1433`) **exclusivamente para o seu IP público**; tráfego interno livre na VPC (`10.20.0.0/16`) |
| **IAM + SSM + S3 Privado** | `role-sql-alwayson-ec2-*` / `sqllab-alwayson-scripts-*` | Provisionamento automatizado via **AWS Systems Manager** sem expor WinRM à internet |
| **EC2 `sql01` (AZ 1)** | `m7i-flex.large` (2 vCPUs / 8 GB RAM, Free Tier) | IP primário `10.20.1.11` (+ Elastic IP), secundários `10.20.1.40` (WSFC) e `10.20.1.50` (Listener), EBS `gp3` 64 GB (`F:\`) |
| **EC2 `sql02` (AZ 2)** | `m7i-flex.large` (2 vCPUs / 8 GB RAM, Free Tier) | IP primário `10.20.2.12` (+ Elastic IP), secundários `10.20.2.40` (WSFC) e `10.20.2.50` (Listener), EBS `gp3` 64 GB (`F:\`) |

### 2. SQL Server 2022 Developer & Always On prontos para failover

- **Instalação 100% automatizada do SQL Server 2022 Developer (licença gratuita):** baixa o ISO oficial direto da CDN da Microsoft, monta via `Mount-DiskImage` e instala silenciosamente (`setup.exe /Q`) com:
  - **Mixed Mode** habilitado e login **`sa`** ativo com senha gerenciada no `terraform.tfvars`
  - **Disco `F:\` formatado em NTFS 64 KB** (`F:\SQLData`, `F:\SQLLog`, `F:\SQLBackup`)
  - **`max server memory` = `5120 MB`** (preservando ~3 GB livres para o Windows e WSFC)
  - Módulo PowerShell **`SqlServer`** e **SSMS** instalados automaticamente
- **Workgroup WSFC (`clusql01`):** criado com `-AdministrativeAccessPoint DNS` e IPs Multi-Subnet (`10.20.1.40` e `10.20.2.40`), `LocalAccountTokenFilterPolicy = 1` e sufixo DNS `sqllab.local`.
- **Certificados X.509 (`sql01_cert` e `sql02_cert`):** Master Key, criação, exportação `.cer`, troca segura via WinRM privado e `GRANT CONNECT` no `Hadr_endpoint` (porta `5022`).
- **Availability Group (`AG-SQLLAB`):** `SYNCHRONOUS_COMMIT`, `AUTOMATIC` failover, `AUTOMATIC` seeding, `SECONDARY_ROLE(ALLOW_CONNECTIONS = ALL)` e banco de teste **`LabAlwaysOnDB`** (tabela `dbo.LabStatus`) já sincronizado.
- **Multi-Subnet Listener (`ag-listener.sqllab.local`):** `10.20.1.50` (AZ 1) e `10.20.2.50` (AZ 2) na porta `1433` — **sem precisar de Load Balancer**, usando a arquitetura Multi-Subnet nativa recomendada pela AWS!

---

## Pré-requisitos (guia para iniciantes)

1. **Conta na AWS** ativa (funciona perfeitamente inclusive no **AWS Free Plan**).
2. **AWS CLI v2** — no Windows:
   ```powershell
   winget install --exact --id Amazon.AWSCLI
   ```
3. **Terraform (>= 1.6)** — no Windows:
   ```powershell
   winget install --exact --id Hashicorp.Terraform
   ```
4. **Git** e *(opcional)* **SQL Server Management Studio (SSMS)** na sua máquina.

> Após instalar via `winget`, abra uma **nova janela do PowerShell** para reconhecer `aws` e `terraform`.

---

## Passo a passo para subir o laboratório do zero

### 1. Clone o repositório e entre na pasta do projeto

```powershell
git clone https://github.com/regianelima/lab-sql2022-alwayson-aws-terraform.git
cd lab-sql2022-alwayson-aws-terraform
```

### 2. Autentique o AWS CLI na sua conta

Escolha o método que preferir:

- **Login rápido pelo navegador (AWS CLI v2.32+):**
  ```powershell
  aws login
  aws configure set region us-east-1
  ```
- **Ou via Access Key de um usuário IAM:**
  ```powershell
  aws configure
  # Informe Access Key ID, Secret Access Key, região us-east-1 e formato json
  ```

Valide a autenticação:
```powershell
aws sts get-caller-identity
```

### 3. Descubra seu IP público atual

```powershell
(Invoke-RestMethod -Uri "https://api.ipify.org?format=json").ip
```

### 4. Crie o arquivo local `terraform.tfvars`

```powershell
Copy-Item terraform.tfvars.example terraform.tfvars
notepad terraform.tfvars
```

Preencha seus valores (o arquivo `terraform.tfvars` é **ignorado pelo Git**):

```hcl
aws_region        = "us-east-1"
allowed_rdp_cidr  = "SEU.IP.PUBLICO.AQUI/32"
admin_username    = "sqladmin"
admin_password    = "SuaSenhaForte!Aws2026#a"
sql_sa_password   = "SuaSenhaForte!Aws2026#b"
sql_cert_password = "SuaSenhaForte!Aws2026#c"
```

> Use senhas fortes (mínimo 12 caracteres com maiúsculas, minúsculas, números e símbolos como `!@#`, evitando `$` e aspas).

### 5. Provisione o laboratório

```powershell
terraform init
terraform plan
terraform apply
```

Digite `yes` para confirmar. O `terraform apply` sobe toda a infraestrutura em menos de **1 minuto** e dispara automaticamente, em segundo plano nas instâncias EC2, a instalação do SQL Server 2022 Developer e a configuração completa do Always On via **AWS SSM** (o setup interno completo leva cerca de **10 a 12 minutos**).

Para consultar os IPs e DNS criados a qualquer momento:
```powershell
terraform output
```

---

## Como conectar ao ambiente

### Opção 1 — Direto do SSMS da sua máquina (Mixed Mode + login `sa`)

A porta `1433` já está liberada no Security Group **apenas para o seu IP**:

1. Abra o **SSMS** na sua máquina.
2. Em **Server name**, informe o Elastic IP ou DNS público exibido em `terraform output`:
   - Nó 1: `<IP_PUBLICO_SQL01>,1433` (ou `ec2-xx-xx-xx-xx.compute-1.amazonaws.com,1433`)
   - Nó 2: `<IP_PUBLICO_SQL02>,1433`
3. Em **Authentication**, selecione **SQL Server Authentication**:
   - **Login:** `sa`
   - **Password:** valor de `sql_sa_password` do seu `terraform.tfvars`
4. Marque **Trust server certificate** (SSMS 19/20+) e clique em **Connect**.

### Opção 2 — Via RDP + SSMS interno (recomendada para testar o Multi-Subnet Listener)

O Listener (`ag-listener.sqllab.local` → `10.20.1.50` / `10.20.2.50`) é privado dentro da VPC. Para testar o failover transparente pelo Listener:

1. Abra a **Conexão de Área de Trabalho Remota (`mstsc`)** e conecte no IP/DNS público de `sql01` ou `sql02`.
2. Faça login com:
   - **Usuário:** `.\sqladmin`
   - **Senha:** valor de `admin_password` do seu `terraform.tfvars`
3. Abra o **SSMS** dentro da VM e conecte em **`ag-listener.sqllab.local`** (SQL Auth com `sa` ou Windows Auth com `sqladmin`):
   - **Dica essencial de Multi-Subnet na AWS:** clique em **Options >> → Additional Connection Parameters** e adicione:
     ```text
     MultiSubnetFailover=True
     ```
     Isso faz o driver testar os dois IPs (`10.20.1.50` e `10.20.2.50`) em paralelo e reconectar instantaneamente após um failover entre Availability Zones!

---

## Roteiro rápido para testar o Always On e Failover Multi-Subnet

Conectado no Listener (`ag-listener.sqllab.local` com `MultiSubnetFailover=True`), execute:

```sql
-- 1. Conferir papel, conectividade e saúde das duas réplicas
SELECT
    @@SERVERNAME AS ServidorAtual,
    ar.replica_server_name AS Replica,
    ars.role_desc AS Papel,
    ars.connected_state_desc AS Conexao,
    drs.synchronization_state_desc AS Sincronizacao,
    drs.synchronization_health_desc AS Saude
FROM sys.availability_replicas ar
JOIN sys.dm_hadr_availability_replica_states ars ON ar.replica_id = ars.replica_id
JOIN sys.dm_hadr_database_replica_states drs ON ar.replica_id = drs.replica_id
ORDER BY ar.replica_server_name;

-- 2. Gravar um registro de teste
INSERT INTO LabAlwaysOnDB.dbo.LabStatus (Mensagem)
VALUES (N'Teste antes do failover Multi-Subnet');

SELECT * FROM LabAlwaysOnDB.dbo.LabStatus;
```

Agora abra uma aba conectada diretamente na réplica **`SECONDARY`** (`sql02`) e execute o failover planejado (sem perda de dados):

```sql
ALTER AVAILABILITY GROUP [AG-SQLLAB] FAILOVER;
```

Em cerca de 5 a 10 segundos:
- O IP `10.20.1.50` (AZ 1) fica `Offline` e o IP `10.20.2.50` (AZ 2) sobe `Online` em `sql02`.
- Uma nova conexão em **`ag-listener.sqllab.local`** (com `MultiSubnetFailover=True`) cai automaticamente em **`sql02`** com todos os dados preservados!

---

## Como destruir o laboratório e zerar custos

Ao terminar os estudos, execute na pasta do projeto:

```powershell
terraform destroy
```

Digite `yes` para confirmar. Em cerca de 1 a 2 minutos toda a VPC, EC2, volumes EBS, Elastic IPs, bucket S3, IAM Role e SSM Association são removidos (**US\$ 0,00** de custo contínuo).

---

## Estrutura de arquivos do projeto

```text
lab-sql2022-alwayson-aws-terraform/
├── versions.tf                  # Versões do Terraform e providers aws / random
├── variables.tf                 # Parâmetros configuráveis (região, AZs, CIDRs, IPs, credenciais)
├── network.tf                   # VPC, 2 Subnets Multi-AZ, IGW, Route Table e Security Group
├── iam_and_s3.tf                # Bucket S3 privado de scripts e IAM Role/Profile para AWS SSM
├── sql_vms.tf                   # 2 EC2 m7i-flex.large Multi-AZ, IPs secundários, EBS 64 GB e Elastic IPs
├── alwayson.tf                  # AWS SSM Association que configura WSFC, Certificados, AG e Listener
├── outputs.tf                   # IPs, DNS públicos, Cluster, AG e Multi-Subnet Listener
├── terraform.tfvars.example     # Modelo de variáveis para copiar localmente
├── .gitignore                   # Proteção para nunca versionar senhas (.tfvars) nem estado (.tfstate)
├── LICENSE                      # Licença MIT
├── README.md                    # Esta documentação
└── scripts/
    ├── setup-sql-node.ps1       # Formata F: (64 KB), firewall, WinRM, baixa ISO SQL 2022 Dev, instala + sa + SSMS
    └── setup-alwayson.ps1       # Cria Workgroup WSFC, Certificados X.509 (5022), AG-SQLLAB e Multi-Subnet Listener
```

---

## Solução de problemas comuns

- **Meu IP público mudou e o RDP/SSMS parou de conectar:**
  Consulte o novo IP com `(Invoke-RestMethod "https://api.ipify.org?format=json").ip`, atualize `allowed_rdp_cidr` no `terraform.tfvars` e rode `terraform apply` (só o Security Group é atualizado, em segundos).
- **Erro `InvalidParameterCombination: The specified instance type is not eligible for Free Tier`:**
  Mantenha `sql_instance_type = "m7i-flex.large"` (elegível ao Free Tier em `us-east-1`). Você pode listar os tipos elegíveis da sua região com `aws ec2 describe-instance-types --filters "Name=free-tier-eligible,Values=true"`.
- **Conexão no Listener demora ou dá timeout após failover:**
  Certifique-se de incluir `MultiSubnetFailover=True` nos parâmetros adicionais da conexão no SSMS (e abrir uma nova conexão caso o cliente esteja segurando um socket antigo em Connection Pool).
- **Acompanhar o progresso interno da instalação (10–12 min após `terraform apply`):**
  Os logs ficam em `C:\LabScripts\setup-sql-node.log` e `C:\LabScripts\alwayson-worker.log` dentro de `sql01` (acessíveis via RDP ou AWS Systems Manager Session Manager).
