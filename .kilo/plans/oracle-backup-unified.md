# Plan: Script Unificado de Backup Datapump Oracle com Múltiplos PDBs

## Objetivo
Criar um script bash unificado (`backup_oracle.sh`) que substitui todos os scripts existentes, realizando backup lógico (Datapump) de todos os PDBs em um CDB Oracle, com separação individual por banco, rotação de logs por quantidade e integração com NFS.

## Contexto
Repositório possui 5 scripts fragmentados (`backup-all-pdbs.sh`, `backup_cold_all_pdbs.sh`, `backup_datapump_pdbs.sh`, `backup_datapump_pdbs_v2.sh`, `backup_datapump_pdbs_v3.sh`). O novo script consolidará toda a funcionalidade em um único script limpo e profissional.

## Arquivo a Criar

### `backup_oracle.sh` - Script Unificado

**Seções do script:**

1. **Cabeçalho e documentação** - Comentários com descrição, uso, requisitos
2. **Configuração centralizada** - Variáveis agrupadas no topo:
   - `ORACLE_HOME`, `ORACLE_SID`, `ORACLE_PDB` (lista de PDBs ou `ALL`)
   - `BACKUP_DIR` (diretório local base)
   - `NFS_MOUNT_POINT` (ponto de montagem NFS)
   - `RETENTION_DAYS` (retenção de backups em dias)
   - `LOG_MAX_COUNT` (quantidade máxima de logs a manter)
   - `DP_PARALLEL` (grau de paralelismo datapump)
   - `ORA_USER` / `ORA_PASS` (opcional, default `/ as sysdba`)

3. **Diretório de estrutura organizada:**
   ```
   $BACKUP_DIR/
   ├── $ORACLE_SID/
   │   ├── $PDB_NAME1/
   │   │   ├── dumpfiles (.dmp)
   │   │   └── logfiles (.log)
   │   ├── $PDB_NAME2/
   │   │   ├── dumpfiles
   │   │   └── logfiles
   │   └── logs/          (logs do script)
   ```

4. **Funções utilitárias:**
   - `log()` - Log com timestamp para arquivo e stdout
   - `rotate_logs()` - Remove logs mais antigos que `LOG_MAX_COUNT` (mantém os N mais recentes por PDB)
   - `cleanup_old_backups()` - Remove dumps com mais de `RETENTION_DAYS` dias
   - `check_prerequisites()` - Valida Oracle Home, conectividade, diretórios, NFS
   - `get_pdb_list()` - Consulta `v$pdbs` para PDBs em READ WRITE (exclui PDB$SEED)
   - `backup_pdb()` - Executa `expdp` para um PDB específico com paralelismo
   - `copy_to_nfs()` - Copia arquivos para NFS após conclusão
   - `send_notification()` - (Opcional) Resumo final do backup

5. **Fluxo principal (main):**
   ```
   1. Validar pré-requisitos (Oracle Home, dirs, NFS montado)
   2. Descobrir lista de PDBs (ou usar lista configurada)
   3. Para cada PDB:
      a. Criar diretório de dump e log do PDB
      b. Executar expdp (FULL=Y ou schemas específicos)
      c. Verificar exit code
      d. Rotacionar logs do PDB
   4. Copiar backups para NFS (diretório por PDB)
   5. Limpeza de backups antigos (local + NFS)
   6. Relatório final de execução
   ```

6. **Tratamento de erros:**
   - `set -euo pipefail` no início
   - Verificação de exit code após cada operação crítica
   - Trap para cleanup em caso de interrupção (SIGINT/SIGTERM)
   - Continuar próximo PDB se um falhar (não abortar tudo)

## Arquivos a Remover (após confirmação)
- `backup-all-pdbs.sh` (RMAN - não solicitado)
- `backup_cold_all_pdbs.sh` (RMAN - não solicitado)
- `backup_datapump_pdbs.sh` (versão antiga)
- `backup_datapump_pdbs_v2.sh` (versão antiga)
- `backup_datapump_pdbs_v3.sh` (versão antiga)

## Arquivo a Manter
- `restore_pdb.sh` - utilitário de restore separado
- `README.md` - será atualizado com documentação do novo script

## Validação
- Revisar sintaxe com `bash -n backup_oracle.sh`
- Verificar estrutura com shellcheck se disponível
- Confirmar que o script é idempotente (pode rodar múltiplas vezes sem erro)
