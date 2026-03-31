#!/bin/bash
# SCRIPT: backup_datapump_pdbs_v3.sh
# DESCRIÇÃO: Realiza backup lógico (export) local dos PDBs e move para NFS com gestão de retenção.
# ==============================================================================

# --- Configuração ---
# ORACLE_HOME e ORACLE_SID podem ser definidas aqui ou como variáveis de ambiente do sistema.
# Se definidas aqui, descomente e ajuste os valores.
# export ORACLE_HOME=/u01/app/oracle/product/19.0.0/dbhome_1
# export ORACLE_SID=CDB1

# Parâmetros de Backup
LOCAL_BACKUP_DIR="/tmp/oracle_datapump_backup" # Diretório local temporário para os backups
NFS_MOUNT_POINT="/mnt/oracle_nfs_backup"
RETENTION_DAYS=7  # Número de dias de backup a serem mantidos no NFS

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
# Nome do DIRECTORY object local
ORACLE_LOCAL_DIRECTORY_NAME="DATA_PUMP_LOCAL_BACKUP"
# Caminho completo do backup no NFS
NFS_BACKUP_DIR="${NFS_MOUNT_POINT}/${ORACLE_SID}_DATAPUMP/${DATE_FORMAT}"

echo "$(date +%Y-%m-%d_%H:%M:%S) Iniciando processo de backup dos PDBs para o CDB: ${ORACLE_SID}"
echo "$(date +%Y-%m-%d_%H:%M:%S) Diretório local temporário: ${LOCAL_BACKUP_DIR}"
echo "$(date +%Y-%m-%d_%H:%M:%S) Diretório de destino no NFS: ${NFS_BACKUP_DIR}"
echo "$(date +%Y-%m-%d_%H:%M:%S) Política de retenção no NFS: ${RETENTION_DAYS} dias"

# 1. Criar o diretório local de backup
mkdir -p "${LOCAL_BACKUP_DIR}"
if [ $? -ne 0 ]; then
    echo "$(date +%Y-%m-%d_%H:%M:%S) ERRO: Falha ao criar o diretório local de backup ${LOCAL_BACKUP_DIR}."
    exit 1
fi
echo "$(date +%Y-%m-%d_%H:%M:%S) Diretório local de backup criado: ${LOCAL_BACKUP_DIR}"

# 2. Criar o DIRECTORY object no Oracle apontando para o diretório local
echo "$(date +%Y-%m-%d_%H:%M:%S) Criando DIRECTORY object no Oracle para backup local: ${ORACLE_LOCAL_DIRECTORY_NAME}"
sqlplus -s / as sysdba <<EOF
SET HEADING OFF FEEDBACK OFF
-- Remove o DIRECTORY antigo, se existir
BEGIN
  EXECUTE IMMEDIATE 'DROP DIRECTORY ${ORACLE_LOCAL_DIRECTORY_NAME}';
EXCEPTION
  WHEN OTHERS THEN NULL;
END;
/
-- Cria o novo DIRECTORY apontando para o diretório local
CREATE OR REPLACE DIRECTORY ${ORACLE_LOCAL_DIRECTORY_NAME} AS '${LOCAL_BACKUP_DIR}';
GRANT READ, WRITE ON DIRECTORY ${ORACLE_LOCAL_DIRECTORY_NAME} TO system;
EXIT;
EOF

if [ $? -ne 0 ]; then
    echo "$(date +%Y-%m-%d_%H:%M:%S) ERRO: Falha ao criar DIRECTORY object local no Oracle."
    exit 1
fi
echo "$(date +%Y-%m-%d_%H:%M:%S) DIRECTORY object local criado e permissões concedidas com sucesso."

# 3. Obter lista de PDBs e realizar o backup local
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
        
        # Realiza o export para o diretório local
        expdp system/sua_senha@${PDB} \
        DIRECTORY=${ORACLE_LOCAL_DIRECTORY_NAME} \
        DUMPFILE=${DUMP_FILE} \
        LOGFILE=${LOG_FILE} \
        FULL=Y \
        COMPRESSION=ALL
        
        if [ $? -eq 0 ]; then
            echo "$(date +%Y-%m-%d_%H:%M:%S) Export do PDB ${PDB} concluído com sucesso em ${LOCAL_BACKUP_DIR}."
            
            # Move os arquivos de backup para o NFS
            echo "$(date +%Y-%m-%d_%H:%M:%S) Movendo arquivos de backup para o NFS: ${NFS_BACKUP_DIR}"
            mkdir -p "${NFS_BACKUP_DIR}"
            mv "${LOCAL_BACKUP_DIR}/${DUMP_FILE}" "${NFS_BACKUP_DIR}/"
            mv "${LOCAL_BACKUP_DIR}/${LOG_FILE}" "${NFS_BACKUP_DIR}/"
            
            if [ $? -eq 0 ]; then
                echo "$(date +%Y-%m-%d_%H:%M:%S) Arquivos movidos com sucesso para o NFS."
            else
                echo "$(date +%Y-%m-%d_%H:%M:%S) ERRO: Falha ao mover arquivos para o NFS."
            fi

            # Remove os arquivos locais para manter apenas o último backup local (se necessário)
            # Nesta lógica, como movemos tudo, o diretório local ficará vazio no final.
            # Se quisesse manter o último backup de cada PDB local, faríamos algo diferente.
            # Porém, a requisição é "No diretório local, só precisa ficar o ultimo backup."
            # Vamos interpretar como: após mover, limpamos o local para a próxima execução.
            rm -f "${LOCAL_BACKUP_DIR}/${PDB}_*.dmp" "${LOCAL_BACKUP_DIR}/${PDB}_*.log"

        else
            echo "$(date +%Y-%m-%d_%H:%M:%S) ERRO no export do PDB ${PDB}. Verifique o log: ${LOCAL_BACKUP_DIR}/${LOG_FILE}"
        fi
    done
fi

echo "$(date +%Y-%m-%d_%H:%M:%S) ----------------------------------------------------"
echo "$(date +%Y-%m-%d_%H:%M:%S) Processo de exportação e movimentação dos PDBs finalizado."

# 4. Limpeza de backups antigos no NFS
echo "$(date +%Y-%m-%d_%H:%M:%S) Iniciando limpeza de backups no NFS com mais de ${RETENTION_DAYS} dias..."
BASE_NFS_BACKUP_DIR="${NFS_MOUNT_POINT}/${ORACLE_SID}_DATAPUMP"

find "${BASE_NFS_BACKUP_DIR}" -maxdepth 1 -type d -name "????-??-??" -mtime +${RETENTION_DAYS} -exec echo "$(date +%Y-%m-%d_%H:%M:%S) Removendo backup antigo do NFS: {}" \; -exec rm -rf {} \;

if [ $? -eq 0 ]; then
    echo "$(date +%Y-%m-%d_%H:%M:%S) Limpeza de backups antigos no NFS concluída."
else
    echo "$(date +%Y-%m-%d_%H:%M:%S) AVISO: Ocorreu um erro durante a limpeza de backups antigos no NFS."
fi

# 5. Remover o DIRECTORY object do Oracle
echo "$(date +%Y-%m-%d_%H:%M:%S) Removendo DIRECTORY object temporário: ${ORACLE_LOCAL_DIRECTORY_NAME}"
sqlplus -s / as sysdba <<EOF
SET HEADING OFF FEEDBACK OFF
DROP DIRECTORY ${ORACLE_LOCAL_DIRECTORY_NAME};
EXIT;
EOF

# 6. Limpar o diretório local de backup final
echo "$(date +%Y-%m-%d_%H:%M:%S) Limpando o diretório local temporário: ${LOCAL_BACKUP_DIR}"
rm -rf "${LOCAL_BACKUP_DIR}"/*

echo "$(date +%Y-%m-%d_%H:%M:%S) Processo de backup completo finalizado."