# 📚 Guia de Uso - Backup Oracle Data Pump para Múltiplos PDBs

Este documento descreve como configurar, executar e monitorar o script de backup Oracle Data Pump.

---

## 📋 Índice

1. [Pré-requisitos](#pré-requisitos)
2. [Instalação e Configuração](#instalação-e-configuração)
3. [Execução do Script](#execução-do-script)
4. [Monitoramento e Logs](#monitoramento-e-logs)
5. [Agendamento com Cron](#agendamento-com-cron)
6. [Troubleshooting](#troubleshooting)

---

## Pré-requisitos

### Sistema Operacional
- **Oracle Linux 7/8/9** ou **RHEL 7/8/9**
- Usuário com permissões de root ou sudo

### Oracle Database
- **Oracle Database 19c+** (Enterprise Edition recomendado)
- Container Database (CDB) configurado
- PDBs em modo `READ WRITE` para backup online

### Ferramentas e Utilitários
```bash
# Verificar se as ferramentas estão instaladas
which expdp      # Oracle Data Pump
which rsync      # Para transferência para NFS
which mailx      # Para envio de email
which curl       # Para webhook Slack/Discord
which bc         # Para cálculos matemáticos
```

### Storage NFS
- Ponto de montagem NFS configurado e permanente (`/etc/fstab`)
- Usuário `oracle` com permissões de leitura/escrita no ponto de montagem

---

## Instalação e Configuração

### Passo 1: Copiar o Script

```bash
# Navegar até o diretório do projeto
cd /path/to/oracle-backup

# Conceder permissão de execução
chmod +x backup_datapump_pdbs_pro.sh
```

### Passo 2: Criar Arquivo de Configuração

```bash
# Copiar o template .env para arquivo real
cp .env.example .env

# Editar o arquivo .env com suas configurações reais
nano .env
```

**Configurações recomendadas:**

| Variável | Valor Recomendado | Descrição |
|----------|-------------------|-----------|
| `ORACLE_HOME` | `/u01/app/oracle/product/19.0.0/dbhome_1` | Diretório do Oracle |
| `ORACLE_SID` | `CDB19C` | SID do Container DB |
| `BACKUP_BASE_DIR` | `/backup/oracle/pdbs` | Diretório base de backups |
| `NFS_MOUNT_POINT` | `/mnt/nfs_backup` | Ponto de montagem NFS |
| `RETENTION_DAYS` | `7` | Dias de retenção |
| `EMAIL_TO` | `dba-team@example.com` | Destino do email |
| `SLACK_WEBHOOK_URL` | `https://hooks.slack.com/services/XXX` | URL do webhook |
| `ORACLE_PASSWORD` | `sua_senha_real` | Senha do usuário Oracle |

### Passo 3: Criar Diretórios Necessários

```bash
# Criar diretório base de backups
mkdir -p /backup/oracle/pdbs/{logs,dumps,archive}

# Criar ponto de montagem NFS (se não existir)
mkdir -p /mnt/nfs_backup/DATA_PUMP_DIR

# Configurar permissões
chown -R oracle:oinstall /backup/oracle/pdbs
chmod 750 /backup/oracle/pdbs
```

### Passo 4: Criar Ponto de Montagem NFS

**Opção A: Via `/etc/fstab`**

```bash
# Adicionar ao /etc/fstab
/mnt/nfs_backup    nfs_server:/backup/path  defaults,_netdev  0 2
```

**Opção B: Manual (temporário)**

```bash
mount -t nfs nfs_server:/backup/path /mnt/nfs_backup
```

### Passo 5: Configurar Email (opcional)

**Via `/etc/mailx/mailrc` ou `/etc/sendmail.cf`:**

```bash
# Exemplo para mailx
MAILTO=dba-team@example.com
FROM_ADDRESS=oracle-backup@localhost
```

---

## Execução do Script

### Modo Normal (Executar Backup Real)

```bash
# Executar backup completo
./backup_datapump_pdbs_pro.sh

# Saída esperada:
# [2026-03-31_22:14:05] INÍCIO DO PROCESSO DE BACKUP ORACLE DATA PUMP
# Ambiente: PRD
# Oracle Home: /u01/app/oracle/product/19.0.0/dbhome_1
# Oracle SID: CDB19C
# Modo DRY-RUN: false
```

### Modo Dry-Run (Simular Backup)

```bash
# Simular backup sem executar operações reais
./backup_datapump_pdbs_pro.sh --dry-run

# Ou usando abreviação
./backup_datapump_pdbs_pro.sh -n

# Saída:
# [2026-03-31_22:14:05] Modo DRY-RUN ativado - Nenhum backup será executado
```

### Usando Lista Manual de PDBs

```bash
# Forçar lista específica de PDBs (ignora descoberta automática)
export PDB_LIST="PDB1 PDB2 PDB3"
./backup_datapump_pdbs_pro.sh
```

---

## Monitoramento e Logs

### Localização dos Logs

| Tipo de Log | Caminho | Descrição |
|-------------|---------|-----------|
| Main Log | `/backup/oracle/pdbs/logs/main.log` | Log principal do script |
| Notifications | `/backup/oracle/pdbs/logs/notifications.log` | Notificações enviadas |
| Metrics | `/backup/oracle/pdbs/metrics.json` | Métricas JSON geradas |

### Monitoramento em Tempo Real

```bash
# Acompanhar log principal
tail -f /backup/oracle/pdbs/logs/main.log

# Acompanhar notificações
tail -f /backup/oracle/pdbs/logs/notifications.log

# Verificar métricas
cat /backup/oracle/pdbs/metrics.json
```

### Exemplo de Métricas JSON

```json
{
    "backup_timestamp": "2026-03-31T22:14:59",
    "start_timestamp": "1711908899",
    "duration_seconds": 1245,
    "environment_tag": "PRD",
    "success_count": 3,
    "fail_count": 0,
    "total_size_bytes": 5368709120,
    "total_size_gb": 5.00,
    "retention_days": 7,
    "nfs_mount_point": "/mnt/nfs_backup",
    "backup_base_dir": "/backup/oracle/pdbs"
}
```

---

## Agendamento com Cron

### Exemplo 1: Backup Diário às 02:00 AM

```bash
# Editar crontab do usuário oracle
crontab -e

# Adicionar linha:
# Minuto Hora Dia Mês DiaDaSemana Comando
0 2 * * * /usr/bin/bash /path/to/oracle-backup/backup_datapump_pdbs_pro.sh >> /dev/null 2>&1
```

### Exemplo 2: Backup a Cada 6 Horas

```bash
# Adicionar linha:
*/6 * * * * /usr/bin/bash /path/to/oracle-backup/backup_datapump_pdbs_pro.sh >> /dev/null 2>&1
```

### Exemplo 3: Backup Semanal (Domingo às 03:00 AM)

```bash
# Adicionar linha:
0 3 * * 0 /usr/bin/bash /path/to/oracle-backup/backup_datapump_pdbs_pro.sh >> /dev/null 2>&1
```

### Exemplo 4: Backup com Notificação de Falha (Nagios/Zabbix)

```bash
# Adicionar linha com redirecionamento para monitoramento
0 2 * * * /usr/bin/bash /path/to/oracle-backup/backup_datapump_pdbs_pro.sh >> /var/log/backup_alerts.log 2>&1
```

**Nota:** O script já envia notificações via email e webhook em caso de falha.

---

## Troubleshooting

### Problema: Script não executa

**Solução:** Verificar variáveis de ambiente

```bash
# Testar execução manual com debug
bash -x /path/to/oracle-backup/backup_datapump_pdbs_pro.sh

# Verificar valores das variáveis
echo "ORACLE_HOME=$ORACLE_HOME"
echo "ORACLE_SID=$ORACLE_SID"
echo "PATH=$PATH"
```

### Problema: Erro de conexão Oracle

**Solução:** Verificar SID e Home

```bash
# Verificar se SID existe
ls -la /u01/app/oracle/product/19.0.0/dbhome_1/dbhome/CDB19C.ora

# Testar conexão SQL*Plus
sqlplus / as sysdba
```

### Problema: NFS não acessível

**Solução:** Verificar mount point

```bash
# Verificar se NFS está montado
mount | grep nfs

# Testar acesso manual
ls -la /mnt/nfs_backup/
```

### Problema: Espaço em disco insuficiente

**Solução:** Liberar espaço ou aumentar retenção

```bash
# Verificar espaço disponível
df -h /backup/oracle/pdbs

# Aumentar RETENTION_DAYS no .env
RETENTION_DAYS=14
```

### Problema: Lock de execução ativo

**Solução:** Aguardar 30 segundos ou liberar manualmente

```bash
# Liberar lock manualmente
rm -f /tmp/datapump_backup.lock
```

---

## 📊 Resumo das Funcionalidades Implementadas

| Categoria | Funcionalidade | Status |
|-----------|---------------|--------|
| 🔒 **Segurança** | Lock de execução para evitar concorrência | ✅ |
| 🔒 **Segurança** | `set -euo pipefail` para tratamento robusto de erros | ✅ |
| 🔒 **Segurança** | Sem hardcode de credenciais (usar .env) | ✅ |
| 🤖 **Automação** | Descoberta automática de PDBs via SQL*Plus | ✅ |
| 🤖 **Automação** | Lista manual de PDBs via variável `PDB_LIST` | ✅ |
| 🤖 **Automação** | Retry automático (até 3 tentativas) por PDB | ✅ |
| 💾 **Armazenamento** | Backup local + transferência para NFS via rsync | ✅ |
| 💾 **Armazenamento** | Rotação automática de logs (manter últimos X dias) | ✅ |
| 📧 **Notificações** | Email via mailx/sendmail | ✅ |
| 📧 **Notificações** | Webhook Slack/Discord via curl | ✅ |
| 📊 **Observabilidade** | Logging detalhado por PDB | ✅ |
| 📊 **Observabilidade** | Métricas JSON geradas automaticamente | ✅ |
| ⚙️ **Flexibilidade** | Modo dry-run para testes sem executar backup | ✅ |
| ⚙️ **Flexibilidade** | Tag de ambiente (DEV/HML/PRD) | ✅ |
| ⚙️ **Flexibilidade** | Configuração via arquivo `.env` | ✅ |

---

## 🎯 Próximos Passos Recomendados

1. **Testar em Ambiente de Desenvolvimento:** Execute com `--dry-run` para validar configuração antes de produção.

2. **Configurar Alertas:** Adicione o script ao seu sistema de monitoramento (Nagios, Zabbix, Prometheus).

3. **Teste de Restauração:** Agende testes periódicos de restauração em ambiente não crítico.

4. **Documentar Procedimentos:** Crie documentação específica para cada PDB e ambiente.

5. **Revisão Semestral:** Revise logs mensalmente para identificar padrões de falha ou gargalos.
