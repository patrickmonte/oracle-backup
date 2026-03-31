# Backup Datapump Oracle — Múltiplos PDBs

Script bash para backup lógico (Datapump) automatizado de múltiplos Pluggable Databases em ambientes Oracle 19c/21c, com separação individual por banco, rotação de logs, retenção configurável e integração com storage NFS.

---

## Índice

- [Visão Geral](#visão-geral)
- [Arquitetura de Saída](#arquitetura-de-saída)
- [Pré-requisitos](#pré-requisitos)
- [Instalação](#instalação)
- [Configuração (`backup_oracle.conf`)](#configuração-backup_oracleconf)
  - [Variáveis de Ambiente](#variáveis-de-ambiente)
  - [Seleção de PDBs](#seleção-de-pdbs)
  - [Diretórios](#diretórios)
  - [Política de Retenção](#política-de-retenção)
  - [Datapump](#datapump)
  - [Notificações](#notificações)
- [Uso do Script](#uso-do-script)
  - [Argumentos CLI](#argumentos-cli)
  - [Exemplos de Execução](#exemplos-de-execução)
- [Multi-Ambiente](#multi-ambiente)
  - [Exemplo: Produção](#exemplo-produção)
  - [Exemplo: Homologação](#exemplo-homologação)
- [Agendamento com Cron](#agendamento-com-cron)
- [Rotação de Logs](#rotação-de-logs)
- [Retenção de Backups](#retenção-de-backups)
- [Notificações por Email](#notificações-por-email)
- [Fluxo de Execução](#fluxo-de-execução)
- [Restauração (`restore_pdb.sh`)](#restauração-restore_pdbsh)
- [Códigos de Saída](#códigos-de-saída)
- [Troubleshooting](#troubleshooting)
- [Melhores Práticas](#melhores-práticas)

---

## Visão Geral

O projeto executa backup lógico completo (`FULL=Y`) de cada PDB usando `expdp` (Oracle Data Pump Export), com as seguintes funcionalidades:

- **Auto-descoberta** de PDBs em modo `READ WRITE` via consulta a `v$pdbs`
- **Separação individual** — cada PDB tem seu próprio diretório de dumps e logs
- **Compressão configurável** — `METADATA_ONLY`, `DATA_ONLY`, `ALL` ou `NONE`
- **Paralelismo** — grau de paralelismo do expdp configurável
- **Rotação de logs** — mantém os N logs mais recentes por PDB (configurável)
- **Retenção de backups** — remove dumps com mais de X dias (local e NFS)
- **Integração NFS** — copia backups para storage compartilhado após conclusão
- **Multi-ambiente** — usa arquivo de configuração externo, mesmo script para todos os ambientes
- **Notificação por email** — envia resumo da execução (opcional)
- **Tratamento de erro** — falha em um PDB não interrompe os demais

---

## Arquitetura de Saída

Cada execução gera a seguinte estrutura de diretórios e arquivos:

```
$BACKUP_BASE/
└── $ORACLE_SID/                          # Ex: CDB19C
    ├── PDB_FATURAMENTO/                  # Um diretório por PDB
    │   ├── PDB_FATURAMENTO_20260331_020000_01.dmp
    │   ├── PDB_FATURAMENTO_20260331_020000_02.dmp   # (se > FILESIZE)
    │   └── PDB_FATURAMENTO_20260331_020000.log
    ├── PDB_ESTOQUE/
    │   ├── PDB_ESTOQUE_20260331_020000_01.dmp
    │   └── PDB_ESTOQUE_20260331_020000.log
    ├── PDB_RH/
    │   ├── PDB_RH_20260331_020000_01.dmp
    │   └── PDB_RH_20260331_020000.log
    └── logs/                              # Logs do próprio script
        ├── backup_20260331_020000.log
        └── backup_20260401_020000.log
```

No NFS, a estrutura é replicada:

```
$NFS_MOUNT/
└── $ORACLE_SID/
    ├── PDB_FATURAMENTO/
    │   └── ... (.dmp copiados)
    ├── PDB_ESTOQUE/
    │   └── ...
    └── PDB_RH/
        └── ...
```

---

## Pré-requisitos

| Requisito | Detalhe |
|-----------|---------|
| Oracle Database | 19c ou 21c Enterprise Edition |
| Sistema Operacional | Linux / Unix |
| Oracle Home | Instalado e configurado |
| Modo ARCHIVELOG | O CDB deve estar em `ARCHIVELOG` |
| Usuário OS | `oracle` ou usuário com permissões SYSDBA |
| Ferramentas | `expdp`, `sqlplus` disponíveis no PATH |
| NFS (opcional) | Ponto de montagem configurado e ativo |

**Permissões necessárias:**
- Escrita no diretório `BACKUP_BASE`
- Escrita no ponto de montagem NFS (se utilizado)
- Privilégio `SYSDBA` no banco de dados

---

## Instalação

1. Copie os arquivos para o servidor Oracle:

```bash
scp backup_oracle.sh backup_oracle.conf restore_pdb.sh oracle@servidor:/opt/oracle/scripts/
```

2. Defina permissões de execução:

```bash
chmod +x /opt/oracle/scripts/backup_oracle.sh
chmod +x /opt/oracle/scripts/restore_pdb.sh
```

3. Configure o arquivo `.conf` (veja seção abaixo).

---

## Configuração (`backup_oracle.conf`)

O arquivo `backup_oracle.conf` contém todas as configurações do backup. O script busca automaticamente este arquivo no mesmo diretório onde está instalado.

### Variáveis de Ambiente

| Variável | Obrigatório | Descrição | Exemplo |
|----------|:-----------:|-----------|---------|
| `ORACLE_HOME` | Sim | Caminho de instalação do Oracle Home | `/u01/app/oracle/product/19.0.0/dbhome_1` |
| `ORACLE_SID` | Sim | SID do Container Database (CDB) | `CDB19C` |
| `ORA_CONN` | Sim | String de conexão. Use `/ as sysdba` para conexão local ou `user/pass@tns_alias` para remota | `/ as sysdba` |

### Seleção de PDBs

| Variável | Obrigatório | Valores Válidos | Descrição |
|----------|:-----------:|-----------------|-----------|
| `PDB_TARGET` | Sim | `ALL`, `LIST` | Modo de seleção dos PDBs |
| `PDB_LIST` | Não | Array bash | Lista de PDBs quando `PDB_TARGET="LIST"` |

**Modo `ALL` — Auto-descoberta:**

```bash
PDB_TARGET="ALL"
PDB_LIST=()
```

O script executa `SELECT name FROM v$pdbs WHERE open_mode = 'READ WRITE'` e faz backup de todos os PDBs encontrados, excluindo `PDB$SEED`.

**Modo `LIST` — Lista explícita:**

```bash
PDB_TARGET="LIST"
PDB_LIST=("PDB_FATURAMENTO" "PDB_ESTOQUE" "PDB_RH")
```

Apenas os PDBs listados serão processados. O script ainda valida que cada PDB está em `READ WRITE` antes de iniciar o backup.

**Override via CLI:**

O argumento `--pdb <NOME>` sobrescreve ambos os modos do config, executando backup de apenas um PDB específico.

### Diretórios

| Variável | Obrigatório | Descrição | Default Sugerido |
|----------|:-----------:|-----------|------------------|
| `BACKUP_BASE` | Sim | Diretório base local onde os dumps são gerados | `/u01/oracle/backup/datapump` |
| `NFS_MOUNT` | Não | Ponto de montagem NFS. Vazio ou ausente = desabilita cópia para NFS | `/mnt/oracle_nfs_backup` |

### Política de Retenção

| Variável | Obrigatório | Descrição | Valores Sugeridos |
|----------|:-----------:|-----------|-------------------|
| `RETENTION_DAYS` | Sim | Dias para manter dumps antes de remover (local + NFS) | `7`, `14`, `30` |
| `LOG_MAX_COUNT` | Sim | Máximo de logs por PDB. Remove os mais antigos quando excedido | `15`, `30`, `60` |

### Datapump

| Variável | Obrigatório | Valores Válidos | Descrição |
|----------|:-----------:|-----------------|-----------|
| `DP_PARALLEL` | Sim | Inteiro >= 1 | Grau de paralelismo do expdp. Use `1` para desabilitar |
| `DP_COMPRESS` | Sim | `METADATA_ONLY`, `DATA_ONLY`, `ALL`, `NONE` | Tipo de compressão dos dumps |

**Detalhes sobre compressão:**

| Valor | Descrição | Trade-off |
|-------|-----------|-----------|
| `METADATA_ONLY` | Comprime apenas metadados | Bom equilíbrio entre tamanho e velocidade |
| `DATA_ONLY` | Comprime apenas dados | Menor tamanho, mais CPU |
| `ALL` | Comprime tudo | Menor tamanho possível, mais CPU e tempo |
| `NONE` | Sem compressão | Mais rápido, maior consumo de disco |

**Nota:** `DP_COMPRESS` requer Oracle Enterprise Edition. Para Standard Edition, use `NONE`.

### Notificações

| Variável | Obrigatório | Descrição |
|----------|:-----------:|-----------|
| `NOTIFY_EMAIL` | Não | Endereço de email para receber resumo da execução. Vazio = desabilitado |

Requer o comando `mail` disponível no sistema operacional.

---

## Uso do Script

### Argumentos CLI

```
./backup_oracle.sh [--config <ARQUIVO>] [--pdb <NOME_PDB>]
```

| Argumento | Obrigatório | Descrição |
|-----------|:-----------:|-----------|
| `--config <ARQUIVO>` | Não | Caminho para o arquivo de configuração. Default: `backup_oracle.conf` no mesmo diretório do script |
| `--pdb <NOME_PDB>` | Não | Executa backup apenas do PDB especificado. Sobrescreve `PDB_TARGET` e `PDB_LIST` do config |

### Exemplos de Execução

**Uso básico (usa `backup_oracle.conf` no mesmo diretório):**

```bash
./backup_oracle.sh
```

**Usando configuração de ambiente específico:**

```bash
./backup_oracle.sh --config /etc/oracle/backup_prod.conf
```

**Backup de um PDB específico:**

```bash
./backup_oracle.sh --config /etc/oracle/backup_prod.conf --pdb PDB_FATURAMENTO
```

**Apenas com configuração local + PDB único:**

```bash
./backup_oracle.sh --pdb PDB_RH
```

---

## Multi-Ambiente

Para usar o mesmo script em produção, homologação e desenvolvimento, crie um arquivo `.conf` para cada ambiente.

### Estrutura recomendada

```
/opt/oracle/scripts/
├── backup_oracle.sh          # Script (não modificar)
├── backup_oracle_prod.conf   # Configuração de produção
├── backup_oracle_homol.conf  # Configuração de homologação
└── restore_pdb.sh
```

### Exemplo: Produção

**`backup_oracle_prod.conf`:**

```bash
# Produção — CDB Principal
export ORACLE_HOME="/u01/app/oracle/product/19.0.0/dbhome_1"
export ORACLE_SID="CDB_PROD"

ORA_CONN="/ as sysdba"

PDB_TARGET="ALL"
PDB_LIST=()

BACKUP_BASE="/u01/oracle/backup/datapump"
NFS_MOUNT="/mnt/nfs_backup_prod"

RETENTION_DAYS=30
LOG_MAX_COUNT=60

DP_PARALLEL=4
DP_COMPRESS="METADATA_ONLY"

NOTIFY_EMAIL="dba@empresa.com"
```

**Execução:**

```bash
./backup_oracle.sh --config /opt/oracle/scripts/backup_oracle_prod.conf
```

### Exemplo: Homologação

**`backup_oracle_homol.conf`:**

```bash
# Homologação — Apenas PDBs específicos, sem NFS
export ORACLE_HOME="/u01/app/oracle/product/19.0.0/dbhome_1"
export ORACLE_SID="CDB_HOMOL"

ORA_CONN="/ as sysdba"

PDB_TARGET="LIST"
PDB_LIST=("PDB_APP_HOMOL" "PDB_TESTE_INTEGRACAO")

BACKUP_BASE="/tmp/backup_oracle"
NFS_MOUNT=""

RETENTION_DAYS=3
LOG_MAX_COUNT=10

DP_PARALLEL=1
DP_COMPRESS="NONE"

NOTIFY_EMAIL=""
```

**Execução:**

```bash
./backup_oracle.sh --config /opt/oracle/scripts/backup_oracle_homol.conf
```

### Exemplo: Conexão remota via TNS

**`backup_oracle_remoto.conf`:**

```bash
# Conexão remota via TNS
export ORACLE_HOME="/u01/app/oracle/product/19.0.0/dbhome_1"
export ORACLE_SID="CDB_REMOTE"

ORA_CONN="backup_user/senha_segura@DB_REMOTE_TNS"

PDB_TARGET="LIST"
PDB_LIST=("PDB_VENDAS" "PDB_FINANCEIRO")

BACKUP_BASE="/u01/oracle/backup/datapump"
NFS_MOUNT="/mnt/nfs_backup"

RETENTION_DAYS=14
LOG_MAX_COUNT=30

DP_PARALLEL=2
DP_COMPRESS="METADATA_ONLY"

NOTIFY_EMAIL="dba@empresa.com"
```

---

## Agendamento com Cron

Edite o crontab do usuário Oracle:

```bash
crontab -e
```

### Backup diário às 02:00 (usa config local)

```cron
0 2 * * * /opt/oracle/scripts/backup_oracle.sh > /dev/null 2>&1
```

### Backup diário com configuração de produção

```cron
0 2 * * * /opt/oracle/scripts/backup_oracle.sh --config /etc/oracle/backup_prod.conf > /dev/null 2>&1
```

### Backup de PDB específico diariamente às 03:00

```cron
0 3 * * * /opt/oracle/scripts/backup_oracle.sh --config /etc/oracle/backup_prod.conf --pdb PDB_FATURAMENTO > /dev/null 2>&1
```

### Backup a cada 6 horas em produção

```cron
0 */6 * * * /opt/oracle/scripts/backup_oracle.sh --config /etc/oracle/backup_prod.conf > /dev/null 2>&1
```

### Backup diário com log de execução preservado pelo cron

```cron
0 2 * * * /opt/oracle/scripts/backup_oracle.sh --config /etc/oracle/backup_prod.conf >> /var/log/oracle_backup_cron.log 2>&1
```

**Nota:** O `> /dev/null 2>&1` evita que o cron envie emails automáticos com a saída padrão. O script já gerencia seus próprios logs internamente.

---

## Rotação de Logs

A rotação é controlada pela variável `LOG_MAX_COUNT` e funciona da seguinte forma:

| Local | O que é rotacionado | Quando |
|-------|---------------------|--------|
| `$CDB_DIR/$PDB/*.log` | Logs do Datapump de cada PDB | Quando excede `LOG_MAX_COUNT` arquivos `.log` |
| `$CDB_DIR/logs/` | Logs do próprio script | Quando excede `LOG_MAX_COUNT` arquivos `backup_*.log` |

Os logs mais antigos (por data de modificação) são removidos primeiro. A rotação ocorre ao final de cada execução bem-sucedida do backup de cada PDB.

**Exemplo:** Com `LOG_MAX_COUNT=30`, se um PDB tiver 35 logs, os 5 mais antigos são removidos automaticamente.

---

## Retenção de Backups

Controlada pela variável `RETENTION_DAYS`. A limpeza ocorre ao final de cada execução, tanto no diretório local quanto no NFS.

| Local | O que é limpo | Critério |
|-------|---------------|----------|
| `$BACKUP_BASE/$ORACLE_SID/*/` | Diretórios de dumps com mais de `RETENTION_DAYS` dias | `-mtime +RETENTION_DAYS` |
| `$NFS_MOUNT/$ORACLE_SID/*/` | Diretórios de dumps no NFS | Mesmo critério |

**Exemplo:** Com `RETENTION_DAYS=7`, backups gerados há mais de 7 dias são removidos.

---

## Notificações por Email

Quando `NOTIFY_EMAIL` está configurado, o script envia um resumo após cada execução:

- **Assunto:** `[OK] Backup Oracle CDB19C - 20260331_020000` (sucesso) ou `[FALHA] ...` (com erros)
- **Corpo:** Data, quantidade de PDBs, sucessos, falhas, caminho do log

**Requisito:** O comando `mail` deve estar disponível no sistema. Para instalar:

```bash
# RHEL / Oracle Linux
yum install mailx

# Debian / Ubuntu
apt install mailutils
```

---

## Fluxo de Execução

O script segue esta sequência a cada execução:

```
1. Parse de argumentos CLI (--config, --pdb)
2. Carregar configuração do arquivo .conf
3. Validar variáveis obrigatórias
4. Verificar pré-requisitos:
   a. ORACLE_HOME existe
   b. expdp e sqlplus disponíveis
   c. Conexão com banco bem-sucedida
   d. Criar diretório de logs
5. Descobrir/validar PDBs:
   a. ALL → consulta v$pdbs
   b. LIST → usar array do config
   c. --pdb → validar PDB existe e está aberto
6. Para cada PDB:
   a. Criar diretório de dump
   b. Criar DIRECTORY object no Oracle
   c. Executar expdp (FULL=Y)
   d. Verificar resultado
   e. Rotacionar logs do PDB
   f. Continuar próximo PDB se falhar
7. Copiar backups para NFS (se configurado e montado)
8. Limpeza de backups antigos (local + NFS)
9. Rotação de logs do script
10. Relatório final
11. Notificação por email (se configurado)
```

---

## Restauração (`restore_pdb.sh`)

O script `restore_pdb.sh` restaura um PDB individual a partir de dumps no NFS usando RMAN.

### Uso

```bash
./restore_pdb.sh <NOME_DO_PDB> <CAMINHO_BACKUP_NFS>
```

### Exemplo

```bash
./restore_pdb.sh PDB_FATURAMENTO /mnt/nfs_backup_prod/CDB19C/PDB_FATURAMENTO
```

### O que o script faz

1. Cataloga os arquivos de backup do diretório NFS no RMAN
2. Fecha o PDB (`ALTER PLUGGABLE DATABASE ... CLOSE`)
3. Restaura os datafiles (`RESTORE PLUGGABLE DATABASE`)
4. Recupera o PDB aplicando archivelogs (`RECOVER PLUGGABLE DATABASE`)
5. Abre o PDB (`ALTER PLUGGABLE DATABASE ... OPEN`)

### Log

O log da restauração é gerado em `/tmp/restore_<PDB>_YYYYMMDD.log`.

```bash
tail -f /tmp/restore_PDB_FATURAMENTO_20260331.log
```

### Antes de restaurar

- Configure `ORACLE_HOME` e `ORACLE_SID` no início do script `restore_pdb.sh`
- Certifique-se de que os archivelogs necessários estão disponíveis
- O PDB deve existir no CDB (se não existir, será necessário recriá-lo antes)

---

## Códigos de Saída

| Código | Significado |
|--------|-------------|
| `0` | Todos os PDBs foram backapeados com sucesso |
| `1` | Um ou mais PDBs falharam, ou erro de configuração/pré-requisito |
| `130` | Script interrompido com SIGINT (Ctrl+C) |
| `143` | Script interrompido com SIGTERM |

Quando há falha parcial (alguns PDBs falham, outros não), o código de saída é `1` e o relatório final lista os PDBs que falharam.

---

## Troubleshooting

### `ERRO: ORACLE_HOME não encontrado`

**Causa:** O caminho em `ORACLE_HOME` no `.conf` não existe no servidor.

**Solução:** Verifique o caminho correto:

```bash
ls -la $ORACLE_HOME
# ou descubra:
cat /etc/oratab
```

Atualize a variável no arquivo `.conf`.

### `ERRO: expdp não encontrado no PATH`

**Causa:** O Oracle Home está correto mas `expdp` não está no diretório `bin/`.

**Solução:** Verifique se o Oracle Database (não apenas o Client) está instalado:

```bash
ls $ORACLE_HOME/bin/expdp
```

### `PDB não encontrado ou não está em modo READ WRITE`

**Causa:** O PDB está fechado, em `MOUNTED` ou em `READ ONLY`.

**Solução:** Verifique o status dos PDBs:

```bash
sqlplus / as sysdba <<EOF
SELECT name, open_mode FROM v\$pdbs;
EOF
```

Abra o PDB se necessário:

```sql
ALTER PLUGGABLE DATABASE PDB_NOME OPEN;
```

### `NFS não está montado. Pulando cópia.`

**Causa:** O ponto de montagem NFS não está ativo.

**Solução:** Verifique e monte o NFS:

```bash
mountpoint -q /mnt/oracle_nfs_backup && echo "Montado" || echo "Não montado"
sudo mount /mnt/oracle_nfs_backup
```

Para montagem automática, configure em `/etc/fstab`.

### `Falha na conexão com o banco de dados`

**Causa:** `ORA_CONN` incorreto, listener parado, ou variáveis de ambiente faltando.

**Solução:**

```bash
# Testar conexão manualmente:
export ORACLE_HOME=/caminho/correto
export ORACLE_SID=CDB19C
export PATH=$ORACLE_HOME/bin:$PATH
sqlplus / as sysdba <<< "SELECT 'OK' FROM dual;"
```

### `PDB_TARGET='LIST' mas PDB_LIST está vazio`

**Causa:** Modo `LIST` selecionado mas array `PDB_LIST` não preenchido.

**Solução:** Preencha o array no `.conf`:

```bash
PDB_TARGET="LIST"
PDB_LIST=("PDB1" "PDB2")
```

### Backup de um PDB falhou mas o script continuou

**Comportamento esperado.** O script foi projetado para continuar processando os demais PDBs mesmo que um falhe. Verifique o relatório final e o log para identificar qual PDB falhou e o motivo.

---

## Melhores Práticas

1. **Teste de restauração periódico** — Execute restore em ambiente de homologação regularmente para validar os backups.

2. **Múltiplos ambientes, múltiplos configs** — Nunca edite o `.sh`. Use um `.conf` por ambiente.

3. **Monitoramento de logs** — Integre a verificação do código de saída e dos logs com seu sistema de monitoramento (Nagios, Zabbix, Prometheus):

```bash
# Exemplo: verificar se o último backup teve sucesso
if /opt/oracle/scripts/backup_oracle.sh --config /etc/oracle/backup_prod.conf; then
    echo "Backup OK" | zabbix_sender -z zabbix-server -s oracle-prod -k backup.status -o 0
else
    echo "Backup FALHOU" | zabbix_sender -z zabbix-server -s oracle-prod -k backup.status -o 1
fi
```

4. **NFS em `/etc/fstab`** — Configure o NFS para montar automaticamente no boot:

```
nfs-server:/export/backup  /mnt/oracle_nfs_backup  nfs  defaults,_netdev  0  0
```

5. **Paralelismo adequado** — Use `DP_PARALLEL` proporcional ao número de CPUs. Valores muito altos podem sobrecarregar o servidor.

6. **Compressão em produção** — `METADATA_ONLY` oferece bom equilíbrio. Use `ALL` apenas se o espaço for crítico e houver CPU disponível.

7. **Retenção** — Alinhe `RETENTION_DAYS` com sua política de retenção corporativa. Combine com backup RMAN para proteção completa (point-in-time recovery).

8. **Segurança do `.conf`** — Se usar `ORA_CONN` com senha, restrinja as permissões do arquivo:

```bash
chmod 600 /opt/oracle/scripts/backup_oracle_prod.conf
chown oracle:dba /opt/oracle/scripts/backup_oracle_prod.conf
```

9. **Backup do CDB (RMAN)** — Este script faz backup lógico (Datapump). Para backup físico completo do CDB (incluindo archivelogs, controlfile, spfile), utilize scripts RMAN complementares.
