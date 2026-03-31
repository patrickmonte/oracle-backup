# Plan: Documentação detalhada e tutorial de uso

## Objetivo
Reescrever completamente o `README.md` com documentação abrangente do `backup_oracle.sh`, `backup_oracle.conf` e `restore_pdb.sh`, incluindo todas as configurações possíveis, exemplos de multi-ambiente, cron, troubleshooting e estrutura de diretórios.

## Arquivo a modificar
- `README.md` — reescrita completa

## Estrutura da documentação

### Seções do README:

1. **Título e badges** — Nome do projeto, descrição curta
2. **Índice** — Links para cada seção
3. **Visão Geral** — O que o projeto faz (Datapump, multi-PDB, rotação logs, NFS)
4. **Arquitetura** — Diagrama textual da estrutura de arquivos de saída:
   ```
   /u01/oracle/backup/datapump/
   ├── CDB19C/
   │   ├── PDB_FATURAMENTO/
   │   │   ├── PDB_FATURAMENTO_20260331_020000_01.dmp
   │   │   └── PDB_FATURAMENTO_20260331_020000.log
   │   ├── PDB_ESTOQUE/
   │   └── logs/
   │       └── backup_20260331_020000.log
   ```
5. **Pré-requisitos** — Oracle 19c/21c, Linux, NFS, permissões, ARCHIVELOG
6. **Instalação** — Como copiar os arquivos para o servidor
7. **Configuração (`backup_oracle.conf`)** — Tabela completa de TODAS as variáveis:
   - `ORACLE_HOME`, `ORACLE_SID`, `ORA_CONN`
   - `PDB_TARGET` (ALL / LIST), `PDB_LIST` (array)
   - `BACKUP_BASE`, `NFS_MOUNT`
   - `RETENTION_DAYS`, `LOG_MAX_COUNT`
   - `DP_PARALLEL`, `DP_COMPRESS` (ALL / DATA_ONLY / METADATA_ONLY / NONE)
   - `NOTIFY_EMAIL`
   - Cada variável com: descrição, valor default, valores válidos, exemplo
8. **Modos de Seleção de PDBs** — Seção dedicada explicando:
   - `PDB_TARGET="ALL"` — auto-descoberta
   - `PDB_TARGET="LIST"` — lista explícita
   - `--pdb <NOME>` — override via CLI
9. **Uso do Script** — Argumentos CLI (`--config`, `--pdb`), exemplos de execução
10. **Multi-Ambiente** — Tutorial passo-a-passo:
    - Criar `backup_oracle_prod.conf`, `backup_oracle_homol.conf`
    - Exemplo completo de cada um
    - Executar com `--config`
11. **Agendamento com Cron** — Exemplos prontos:
    - Backup diário às 02:00
    - Backup com config específico
    - Backup de PDB único
12. **Rotação de Logs** — Como funciona (por quantidade, `LOG_MAX_COUNT`)
13. **Retenção de Backups** — Como funciona (`RETENTION_DAYS`, local + NFS)
14. **Notificações por Email** — Como configurar `NOTIFY_EMAIL`
15. **Estrutura de Saída** — Tabela do que cada execução gera
16. **Restauração (`restore_pdb.sh`)** — Uso, exemplo, log
17. **Códigos de Saída** — 0 = sucesso, 1 = falha (parcial ou total)
18. **Troubleshooting** — Problemas comuns e soluções:
    - ORACLE_HOME não encontrado
    - PDB não em READ WRITE
    - NFS não montado
    - expdp não encontrado
    - Falha de conexão
19. **Melhores Práticas** — Dicas de produção

## Validação
- Revisar que todos os valores de configuração do `.conf` e do `.sh` estão documentados
- Verificar que exemplos de cron estão corretos
- Confirmar que exemplos multi-ambiente são práticos e funcionais
