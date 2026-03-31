#!/bin/bash
# SCRIPT: backup_datapump_pdbs_v2.sh
# DESCRIÇÃO: Realiza um backup lógico (export) de todos os PDBs abertos com gestão de pastas e retenção.
# ==============================================================================

# --- Configuração ---
# ORACLE_HOME e ORACLE_SID podem ser definidas aqui ou como variáveis de ambiente do sistema.
# Se definidas aqui, descomente e ajuste os valores.
# export ORACLE_HOME=/u01/app/oracle/product/19.0.0/dbhome_1
# export ORACLE_SID=CDB1

# Parâmetros de Backup
NFS_MOUNT_POINT="/mnt/oracle_nfs_backup"
RETENTION_DAYS=7  # Número de dias de backup a serem mantidos

# Validação de Variáveis de Ambiente
if [ -z "$ORACLE_HOME" ]; then
    echo "$(date +%Y-%m-%d_%H:%M:%S) ERRO: ORACLE_HOME não está definido."
    exit 1
fi

if [ -z "$ORACLE_SID" ]; then
    echo "$(date +%Y-%m-%d_%H:%M:%S) ERRO: ORACLE_SID não está definido."
    exit 1
fi

export PATH=$ORACLE_HOME/bin:$PATH

# Validação do Ponto de Montagem NFS
if [ ! -d "${NFS_MOUNT_POINT}" ]; then
    echo "$(date +%Y-%m-%d_%H:%M:%S) ERRO: O ponto de montagem NFS ${NFS_MOUNT_POINT} não está acessível."
    exit 1
fi

# --- Lógica do Backup ---

# Formato de data para o nome do diretório (AAAA-MM-DD)
DATE_FORMAT=$(date +%Y-%m-%d)
# Nome do DIRECTORY object dinâmico
ORACLE_DIRECTORY_NAME="DATA_PUMP_BACKUP_${DATE_FORMAT}"
# Caminho completo do backup do dia
BACKUP_DIR="${NFS_MOUNT_POINT}/${ORACLE_SID}_DATAPUMP/${DATE_FORMAT}"

echo "$(date +%Y-%m-%d_%H:%M:%S) Iniciando processo de backup dos PDBs para o CDB: ${ORACLE_SID}"
echo "$(date +%Y-%m-%d_%H:%M:%S) Diretório de destino: ${BACKUP_DIR}"
echo "$(date +%Y-%m-%d_%H:%M:%S) Política de retenção: ${RETENTION_DAYS} dias"

# 1. Criar o diretório de backup no sistema de arquivos
mkdir -p "${BACKUP_DIR}"
if [ $? -ne 0 ]; then
    echo "$(date +%Y-%m-%d_%H:%M:%S) ERRO: Falha ao criar o diretório de backup ${BACKUP_DIR}."
    exit 1
fi
echo "$(date +%Y-%m-%d_%H:%M:%S) Diretório de backup criado: ${BACKUP_DIR}"

# 2. Criar o DIRECTORY object no Oracle apontando para o backup do dia
echo "$(date +%Y-%m-%d_%H:%M:%S) Criando DIRECTORY object no Oracle: ${ORACLE_DIRECTORY_NAME}"
sqlplus -s / as sysdba <<EOF
SET HEADING OFF FEEDBACK OFF
-- Remove o DIRECTORY antigo, se existir, para evitar erros
BEGIN
  EXECUTE IMMEDIATE 'DROP DIRECTORY ${ORACLE_DIRECTORY_NAME}';
EXCEPTION
  WHEN OTHERS THEN NULL; -- Ignora erro se o diretório não existir
END;
/
-- Cria o novo DIRECTORY apontando para o diretório de backup do dia
CREATE OR REPLACE DIRECTORY ${ORACLE_DIRECTORY_NAME} AS '${BACKUP_DIR}';
-- Concede permissão para o usuário de backup (ex: system)
GRANT READ, WRITE ON DIRECTORY ${ORACLE_DIRECTORY_NAME} TO system;
EXIT;
EOF

if [ $? -ne 0 ]; then
    echo "$(date +%Y-%m-%d_%H:%M:%S) ERRO: Falha ao criar DIRECTORY object no Oracle."
    exit 1
fi
echo "$(date +%Y-%m-%d_%H:%M:%S) DIRECTORY object criado e permissões concedidas com sucesso."

# 3. Obter lista de PDBs e realizar o backup
PDB_LIST=$(sqlplus -s / as sysdba <<EOF
SET HEADING OFF FEEDBACK OFF PAGESIZE 0
SELECT name FROM v\\$pdbs WHERE name != 'PDB\\$SEED' AND open_mode = 'READ WRITE';
EXIT;
EOF
)

if [ -z "$PDB_LIST" ]; then
    echo "$(date +%Y-%m-%d_%H:%M:%S) AVISO: Nenhum PDB aberto em modo READ WRITE encontrado."
else
    for PDB in ${PDB_LIST}; do
        echo "$(date +%Y-%m-%d_%H:%M:%S) ----------------------------------------------------"
        echo "$(date +%Y-%m-%d_%H:%M:%S) Iniciando export do PDB: ${PDB}"
        DUMP_FILE="${PDB}_${DATE_FORMAT}.dmp"
        LOG_FILE="${PDB}_${DATE_FORMAT}.log"
        
        expdp system/sua_senha@${PDB} \
        DIRECTORY=${ORACLE_DIRECTORY_NAME} \
        DUMPFILE=${DUMP_FILE} \
        LOGFILE=${LOG_FILE} \
        FULL=Y \
        COMPRESSION=ALL
        
        if [ $? -eq 0 ]; then
            echo "$(date +%Y-%m-%d_%H:%M:%S) Export do PDB ${PDB} concluído com sucesso."
        else
            echo "$(date +%Y-%m-%d_%H:%M:%S) ERRO no export do PDB ${PDB}. Verifique o log: ${BACKUP_DIR}/${LOG_FILE}"
        fi
    done
fi

echo "$(date +%Y-%m-%d_%H:%M:%S) ----------------------------------------------------"
echo "$(date +%Y-%m-%d_%H:%M:%S) Processo de exportação dos PDBs finalizado."

# 4. Limpeza de backups antigos
echo "$(date +%Y-%m-%d_%H:%M:%S) Iniciando limpeza de backups com mais de ${RETENTION_DAYS} dias..."
BASE_BACKUP_DIR="${NFS_MOUNT_POINT}/${ORACLE_SID}_DATAPUMP"

# Encontra e remove diretórios de backup antigos
# O comando 'find' é usado para localizar diretórios cujo nome seja uma data
# e que sejam mais antigos que o número de dias de retenção.
find "${BASE_BACKUP_DIR}" -maxdepth 1 -type d -name "????-??-??" -mtime +${RETENTION_DAYS} -exec echo "$(date +%Y-%m-%d_%H:%M:%S) Removendo backup antigo: {}" \; -exec rm -rf {} \;

if [ $? -eq 0 ]; then
    echo "$(date +%Y-%m-%d_%H:%M:%S) Limpeza de backups antigos concluída."
else
    echo "$(date +%Y-%m-%d_%H:%M:%S) AVISO: Ocorreu um erro durante a limpeza de backups antigos."
fi

# 5. Remover o DIRECTORY object do Oracle (opcional, mas boa prática)
echo "$(date +%Y-%m-%d_%H:%M:%S) Removendo DIRECTORY object temporário: ${ORACLE_DIRECTORY_NAME}"
sqlplus -s / as sysdba <<EOF
SET HEADING OFF FEEDBACK OFF
DROP DIRECTORY ${ORACLE_DIRECTORY_NAME};
EXIT;
EOF

echo "$(date +%Y-%m-%d_%H:%M:%S) Processo de backup completo finalizado."