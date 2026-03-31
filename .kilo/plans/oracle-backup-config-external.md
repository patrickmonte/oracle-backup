# Plan: Externalizar configuração para arquivo .conf

## Objetivo
Extrair todas as variáveis de configuração do `backup_oracle.sh` para um arquivo externo `backup_oracle.conf`, permitindo reutilizar o mesmo script em múltiplos ambientes (produção, homologação, etc.) apenas trocando o arquivo de configuração.

## Mudanças

### 1. Criar `backup_oracle.conf` (arquivo de configuração modelo)
- Formato bash sourceável (`KEY=VALUE`)
- Contém todas as variáveis que hoje estão hardcoded no script
- Seção de PDBs: opção `PDB_TARGET="ALL"` (auto-descoberta) ou lista explícita `PDB_LIST=("PDB1" "PDB2")`
- Comentários explicativos para cada variável

Variáveis a externalizar:
- `ORACLE_HOME`, `ORACLE_SID`
- `ORA_CONN`
- `PDB_TARGET` / `PDB_LIST`
- `BACKUP_BASE`, `NFS_MOUNT`
- `RETENTION_DAYS`, `LOG_MAX_COUNT`
- `DP_PARALLEL`, `DP_COMPRESS`
- `NOTIFY_EMAIL`

### 2. Modificar `backup_oracle.sh`

**Alterações:**

a) **Novo argumento `--config`** (padrão: `backup_oracle.conf` no mesmo diretório do script):
```
./backup_oracle.sh --config /path/to/prod.conf [--pdb <NOME>]
```

b) **Substituir seção de configuração hardcoded** por função `load_config()`:
- Detectar diretório do script via `SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"`
- Default do config: `${SCRIPT_DIR}/backup_oracle.conf`
- Validar que o arquivo existe
- Sourcear com `source "${CONFIG_FILE}"`
- Validar variáveis obrigatórias após source

c) **Ajustar lógica de PDB list** para suportar `PDB_LIST` array:
- Se `PDB_TARGET="ALL"` → descoberta automática (comportamento atual)
- Se `PDB_LIST` está definido como array → usar lista explícita do config
- `--pdb` CLI continua sobrescrevendo ambos

d) **Log do config utilizado** no início da execução

### 3. Estrutura do config file
```bash
# backup_oracle.conf - Configuração do backup Datapump Oracle
ORACLE_HOME="/u01/app/oracle/product/19.0.0/dbhome_1"
ORACLE_SID="CDB19C"
ORA_CONN="/ as sysdba"
PDB_TARGET="ALL"
BACKUP_BASE="/u01/oracle/backup/datapump"
NFS_MOUNT="/mnt/oracle_nfs_backup"
RETENTION_DAYS=7
LOG_MAX_COUNT=30
DP_PARALLEL=2
DP_COMPRESS="METADATA_ONLY"
NOTIFY_EMAIL=""
```

## Arquivos
- **Criar:** `backup_oracle.conf` (exemplo/template)
- **Modificar:** `backup_oracle.sh` (refatorar seção de config + adicionar `load_config` + ajustar `main`)

## Validação
- `bash -n backup_oracle.sh`
- Testar que `backup_oracle.sh` sem `--config` busca `backup_oracle.conf` no mesmo dir
- Testar que `--config /path/to/file.conf` funciona
