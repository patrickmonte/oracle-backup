#!/bin/bash
#===============================================================================
# SCRIPT: backup_datapump_pdbs_pro.sh
# DESCRIÇÃO: Backup lógico (Data Pump) de múltiplos PDBs em ambiente Oracle 19c+
#            com notificações, métricas e robustez de produção.
# AUTOR: DBA Senior - Especialista em Automação Oracle
# VERSÃO: 4.0
# DATA: 31/03/2026
# USO: ./backup_datapump_pdbs_pro.sh [DRY_RUN]
#===============================================================================

set -euo pipefail

#-------------------------------------------------------------------------------
# CONFIGURAÇÃO GERAL (MODIFIQUE SE NECESSÁRIO)
#-------------------------------------------------------------------------------

# --- Variáveis de Ambiente Oracle (usar variáveis de ambiente do sistema) ---
export ORACLE_HOME="${ORACLE_HOME:-/u01/app/oracle/product/19.0.0/dbhome_1}"
export ORACLE_SID="${ORACLE_SID:-CDB19C}"
export PATH="${ORACLE_HOME}/bin:${PATH}"

# --- Configuração de Backup ---
BACKUP_BASE_DIR="/backup/oracle/pdbs"
NFS_MOUNT_POINT="/mnt/nfs_backup"
RETENTION_DAYS=7  # Dias de retenção para logs e backups antigos

# --- Configuração de Notificação ---
EMAIL_FROM="oracle-backup@localhost"
EMAIL_TO="dba-team@example.com"
SLACK_WEBHOOK_URL="${SLACK_WEBHOOK_URL:-https://hooks.slack.com/services/XXX}"

# --- Configuração do Oracle Data Pump ---
ORACLE_USER="system"
ORACLE_PASSWORD="${ORACLE_PASSWORD:-sua_senha}"
DATA_PUMP_PARALLELISM=4
DATA_PUMP_COMPRESSION="ALL"

# --- Variáveis de Controle ---
DRY_RUN_MODE=false
ENVIRONMENT_TAG="${ENVIRONMENT_TAG:-PRD}"  # DEV, HML, PRD
LOCK_FILE="/tmp/datapump_backup.lock"
MAX_RETRIES=3
RETRY_DELAY=60  # Segundos entre tentativas

# --- Diretórios de Logs e Métricas ---
LOG_DIR="${BACKUP_BASE_DIR}/logs"
METRICS_FILE="${BACKUP_BASE_DIR}/metrics.json"
NOTIFICATION_LOG="${LOG_DIR}/notifications.log"

#-------------------------------------------------------------------------------
# FUNÇÕES AUXILIARES E UTILITÁRIAS
#-------------------------------------------------------------------------------

# Função para imprimir cabeçalho de log
log_header() {
    local timestamp=$(date +"%Y-%m-%d_%H:%M:%S")
    echo "[$timestamp] $*" | tee -a "${LOG_DIR}/main.log"
}

# Função para imprimir rodapé de log
log_footer() {
    local timestamp=$(date +"%Y-%m-%d_%H:%M:%S")
    echo "[$timestamp] $*" | tee -a "${LOG_DIR}/main.log"
}

# Função para logar notificação (email ou webhook)
send_notification() {
    local status="$1"
    local message="$2"
    local timestamp=$(date +"%Y-%m-%d_%H:%M:%S")
    
    # Logar no arquivo de notificações
    echo "[$timestamp] [$status] $message" >> "${NOTIFICATION_LOG}"
    
    # Enviar email via mailx
    if command -v mailx &> /dev/null; then
        log_header "ENVIANDO EMAIL: ${status} - ${message}"
        echo "$message" | mailx -s "[Oracle Backup] ${status}" \
            -r "${EMAIL_FROM}" \
            -a "/etc/ssl/certs/ca-certificates.crt" \
            "${EMAIL_TO}" 2>/dev/null || log_footer "Email não enviado (verifique configuração)"
    fi
    
    # Enviar webhook Slack/Discord via curl
    if command -v curl &> /dev/null && [ -n "${SLACK_WEBHOOK_URL:-}" ]; then
        local payload=$(cat <<EOF
{
    "text": "[Oracle Backup] ${status} - ${message}",
    "username": "Oracle Backup Bot",
    "icon_emoji": ":database:"
}
EOF
)
        
        log_header "ENVIANDO WEBHOOK SLACK"
        curl -sX POST \
            -H 'Content-type: application/json' \
            --data "${payload}" \
            "${SLACK_WEBHOOK_URL}" 2>/dev/null || log_footer "Webhook não enviado (verifique URL)"
    fi
    
    # Logar status no main.log
    log_header "NOTIFICAÇÃO ENVIADA: ${status} - ${message}"
}

# Função para verificar espaço em disco
check_disk_space() {
    local min_free_mb="${1:-5000}"  # Mínimo de 5GB livre
    
    log_header "Verificando espaço em disco..."
    
    local available_kb=$(df -k "${BACKUP_BASE_DIR}" | tail -1 | awk '{print $4}')
    local available_mb=$((available_kb / 1024))
    
    if [ "${available_mb}" -lt "${min_free_mb}" ]; then
        log_header "ERRO: Espaço em disco insuficiente (${available_mb}MB < ${min_free_mb}MB)"
        send_notification "FALHA" "Espaço em disco insuficiente: ${available_mb}MB livres (mínimo requerido: ${min_free_mb}MB)"
        return 1
    fi
    
    log_header "OK: Espaço em disco suficiente (${available_mb}MB livres)"
    return 0
}

# Função para criar diretórios necessários
create_directories() {
    log_header "Criando estrutura de diretórios..."
    
    mkdir -p "${LOG_DIR}"
    mkdir -p "${BACKUP_BASE_DIR}/dumps"
    mkdir -p "${BACKUP_BASE_DIR}/archive"
    
    # Criar subdiretórios por PDB (serão criados dinamicamente durante o backup)
    
    log_header "Diretórios criados com sucesso"
}

# Função para rotar logs antigos (manter apenas últimos RETENTION_DAYS dias)
rotate_logs() {
    log_header "Rotando logs antigos (${RETENTION_DAYS} dias)..."
    
    # Remover logs mais antigos que RETENTION_DAYS
    find "${LOG_DIR}" -type f -name "*.log" -mtime +${RETENTION_DAYS} -delete
    
    # Remover backups antigos do archive (opcional)
    if [ -d "${BACKUP_BASE_DIR}/archive" ]; then
        find "${BACKUP_BASE_DIR}/archive" -maxdepth 1 -type d \
            -name "????-??-??" -mtime +${RETENTION_DAYS} -exec rm -rf {} \;
    fi
    
    log_header "Logs antigos removidos com sucesso"
}

# Função para gerar métricas JSON
generate_metrics() {
    local start_time="$1"
    local end_time="$2"
    local total_duration="$3"
    local success_count="${4:-0}"
    local fail_count="${5:-0}"
    
    # Calcular tamanho total dos dumps
    local total_size_bytes=0
    if [ -d "${BACKUP_BASE_DIR}/dumps" ]; then
        total_size_bytes=$(find "${BACKUP_BASE_DIR}/dumps" -name "*.dmp" -type f -exec stat -c%s {} \; 2>/dev/null | awk '{sum+=$1} END {print sum+0}')
    fi
    
    # Gerar métricas JSON
    cat > "${METRICS_FILE}" <<EOF
{
    "backup_timestamp": "${end_time}",
    "start_timestamp": "${start_time}",
    "duration_seconds": ${total_duration},
    "environment_tag": "${ENVIRONMENT_TAG}",
    "success_count": ${success_count},
    "fail_count": ${fail_count},
    "total_size_bytes": ${total_size_bytes},
    "total_size_gb": $(echo "scale=2; ${total_size_bytes} / 1073741824" | bc),
    "retention_days": ${RETENTION_DAYS},
    "nfs_mount_point": "${NFS_MOUNT_POINT}",
    "backup_base_dir": "${BACKUP_BASE_DIR}"
}
EOF
    
    log_header "Métricas geradas: ${METRICS_FILE}"
}

# Função para verificar lock de execução
check_execution_lock() {
    if [ -f "${LOCK_FILE}" ]; then
        local lock_owner=$(cat "${LOCK_FILE}")
        log_header "ERRO: Lock de execução ativo (owner: ${lock_owner})"
        
        # Tentar liberar o lock após 30 segundos
        sleep 30
        
        if [ -f "${LOCK_FILE}" ]; then
            send_notification "FALHA" "Lock de execução não liberado por ${lock_owner}"
            return 1
        fi
    fi
    
    log_header "Lock disponível para execução"
    return 0
}

# Função para criar lock de execução
create_execution_lock() {
    echo $$ > "${LOCK_FILE}"
    log_header "Lock de execução criado (PID: $$)"
}

# Função para liberar lock de execução
release_execution_lock() {
    rm -f "${LOCK_FILE}"
    log_header "Lock de execução liberado"
}

#-------------------------------------------------------------------------------
# FUNÇÕES DE DESCOBERTA DE PDBs
#-------------------------------------------------------------------------------

# Função para obter lista de PDBs (automática ou manual)
discover_pdbs() {
    local pdb_list=""
    
    # Verificar se lista foi fornecida via variável de ambiente
    if [ -n "${PDB_LIST:-}" ]; then
        log_header "Usando lista de PDBs fornecida: ${PDB_LIST}"
        IFS=' ' read -ra pdb_array <<< "${PDB_LIST}"
        for pdb in "${pdb_array[@]}"; do
            pdb=$(echo "$pdb" | xargs)  # Remover espaços extras
            [ -n "$pdb" ] && pdb_list+="${pdb} "
        done
    else
        log_header "Descobrindo PDBs ativos automaticamente..."
        
        # Executar query SQL para obter PDBs abertos em READ WRITE
        pdb_list=$(sqlplus -s / as sysdba <<EOF 2>&1
SET HEADING OFF FEEDBACK OFF PAGESIZE 0
SELECT name FROM v\$pdbs 
WHERE name != 'PDB\$SEED' 
AND open_mode = 'READ WRITE';
EXIT;
EOF
)
        
        # Tratar erros de conexão
        if [ $? -ne 0 ]; then
            log_header "ERRO: Falha ao conectar com Oracle para descoberta de PDBs"
            send_notification "FALHA" "Não foi possível descobrir PDBs. Verifique ORACLE_HOME e ORACLE_SID."
            return 1
        fi
        
        # Remover espaços extras e vazios
        pdb_list=$(echo "$pdb_list" | xargs)
        
        log_header "PDBs descobertos: ${pdb_list}"
    fi
    
    echo "${pdb_list}"
}

#-------------------------------------------------------------------------------
# FUNÇÕES DE BACKUP DATA PUMP
#-------------------------------------------------------------------------------

# Função para executar backup Data Pump com retry automático
backup_pdb() {
    local pdb_name="$1"
    local max_attempts="${2:-${MAX_RETRIES}}"
    local attempt=1
    
    log_header "Iniciando backup do PDB: ${pdb_name}"
    
    while [ "${attempt}" -le "${max_attempts}" ]; do
        log_header "Tentativa ${attempt}/${max_attempts} para backup de ${pdb_name}"
        
        # Gerar nome do arquivo com timestamp
        local timestamp=$(date +"%Y%m%d_%H%M%S")
        local dump_file="${timestamp}_${pdb_name}.dmp"
        local log_file="${timestamp}_${pdb_name}.log"
        
        # Executar expdp
        log_header "Executando expdp para ${pdb_name}..."
        
        if [ "${DRY_RUN_MODE}" = true ]; then
            log_header "[DRY-RUN] expdp seria executado para ${pdb_name}"
            send_notification "SUCESSO (DRY-RUN)" "Backup de ${pdb_name} simulado"
        else
            expdp "${ORACLE_USER}/${ORACLE_PASSWORD}@${pdb_name}" \
                FULL=Y \
                COMPRESSION="${DATA_PUMP_COMPRESSION}" \
                PARALLEL="${DATA_PUMP_PARALLELISM}" \
                DUMPFILE="${dump_file}" \
                LOGFILE="${log_file}" \
                DIRECTORY="DATA_PUMP_DIR" 2>&1 | tee -a "${LOG_DIR}/${pdb_name}_${timestamp}.log"
            
            local exit_code=$?
            
            if [ ${exit_code} -eq 0 ]; then
                log_header "Backup de ${pdb_name} concluído com sucesso (Tentativa ${attempt}/${max_attempts})"
                
                # Verificar se arquivo foi gerado
                if [ -f "${BACKUP_BASE_DIR}/dumps/${dump_file}" ]; then
                    local file_size=$(stat -c%s "${BACKUP_BASE_DIR}/dumps/${dump_file}")
                    log_header "Arquivo gerado: ${dump_file} (${file_size} bytes)"
                    
                    # Transferir para NFS
                    transfer_to_nfs "${dump_file}" "${log_file}"
                else
                    log_header "ERRO: Arquivo de backup não foi gerado"
                    send_notification "FALHA" "Backup de ${pdb_name} falhou - arquivo não gerado"
                fi
                
                return 0
            else
                log_header "ERRO: Backup de ${pdb_name} falhou (exit code: ${exit_code})"
                
                if [ "${attempt}" -lt "${max_attempts}" ]; then
                    log_header "Aguardando ${RETRY_DELAY}s antes da próxima tentativa..."
                    sleep "${RETRY_DELAY}"
                    attempt=$((attempt + 1))
                else
                    log_header "ERRO: Máximo de tentativas atingido para ${pdb_name}"
                    send_notification "FALHA" "Backup de ${pdb_name} falhou após ${max_attempts} tentativas"
                fi
            fi
        fi
    done
    
    return 1
}

# Função para transferir arquivos para NFS via rsync
transfer_to_nfs() {
    local dump_file="$1"
    local log_file="$2"
    
    local nfs_dest_dir="${NFS_MOUNT_POINT}/DATA_PUMP_DIR"
    
    # Criar diretório de destino no NFS se não existir
    mkdir -p "${nfs_dest_dir}" 2>/dev/null || true
    
    log_header "Transferindo para NFS: ${dump_file} e ${log_file}"
    
    # Validar se mount está ativo
    if ! mount | grep -q "${NFS_MOUNT_POINT}"; then
        log_header "AVISO: Mount do NFS não detectado (pode ser temporário)"
    fi
    
    # Usar rsync para transferir com verificação
    if command -v rsync &> /dev/null; then
        rsync -av --progress \
            "${BACKUP_BASE_DIR}/dumps/${dump_file}" \
            "${BACKUP_BASE_DIR}/logs/${log_file}" \
            "${nfs_dest_dir}/" 2>&1 | tee -a "${LOG_DIR}/rsync.log"
        
        if [ $? -eq 0 ]; then
            log_header "Transferência para NFS concluída com sucesso"
        else
            log_header "ERRO: Transferência para NFS falhou"
            send_notification "FALHA" "Falha ao transferir backup para NFS"
        fi
    else
        log_header "AVISO: rsync não disponível, copiando manualmente"
        cp "${BACKUP_BASE_DIR}/dumps/${dump_file}" "${nfs_dest_dir}/" 2>/dev/null || true
        cp "${BACKUP_BASE_DIR}/logs/${log_file}" "${nfs_dest_dir}/" 2>/dev/null || true
        
        if [ -f "${nfs_dest_dir}/${dump_file}" ] && [ -f "${nfs_dest_dir}/${log_file}" ]; then
            log_header "Transferência para NFS concluída (cópia manual)"
        else
            log_header "ERRO: Transferência para NFS falhou"
        fi
    fi
}

#-------------------------------------------------------------------------------
# FUNÇÕES DE COMPRESSÃO ADICIONAL
#-------------------------------------------------------------------------------

# Função para comprimir dumps com gzip (opcional)
compress_dumps() {
    local compress_dir="${1}"
    
    log_header "Comprimindo dumps com gzip..."
    
    if [ -d "${compress_dir}" ]; then
        find "${compress_dir}" -name "*.dmp" -type f -exec gzip {} \; 2>/dev/null || true
        
        # Verificar se compressão foi bem-sucedida
        local compressed_count=$(find "${compress_dir}" -name "*.dmp.gz" -type f | wc -l)
        
        if [ "${compressed_count}" -gt 0 ]; then
            log_header "Compressão concluída: ${compressed_count} arquivos comprimidos"
        else
            log_header "AVISO: Nenhum arquivo foi comprimido"
        fi
    fi
}

#-------------------------------------------------------------------------------
# FUNÇÕES DE VERIFICAÇÃO E VALIDAÇÃO
#-------------------------------------------------------------------------------

# Função para validar ambiente Oracle
validate_oracle_environment() {
    log_header "Validando ambiente Oracle..."
    
    # Verificar ORACLE_HOME
    if [ ! -d "${ORACLE_HOME}" ]; then
        log_header "ERRO: ORACLE_HOME não encontrado: ${ORACLE_HOME}"
        send_notification "FALHA" "ORACLE_HOME inválido: ${ORACLE_HOME}"
        return 1
    fi
    
    # Verificar ORACLE_SID
    if [ ! -f "${ORACLE_HOME}/dbhome/${ORACLE_SID}.ora" ]; then
        log_header "ERRO: SID Oracle não encontrado: ${ORACLE_SID}"
        send_notification "FALHA" "ORACLE_SID inválido: ${ORACLE_SID}"
        return 1
    fi
    
    # Verificar binários do Oracle
    if ! command -v expdp &> /dev/null; then
        log_header "ERRO: expdp não encontrado em PATH"
        send_notification "FALHA" "expdp não disponível no PATH"
        return 1
    fi
    
    log_header "Ambiente Oracle validado com sucesso"
    return 0
}

#-------------------------------------------------------------------------------
# FUNÇÕES DE AUDITORIA E MÉTRICAS
#-------------------------------------------------------------------------------

# Função para calcular tempo de execução
calculate_duration() {
    local start_epoch="$1"
    local end_epoch="$2"
    
    echo $((end_epoch - start_epoch))
}

# Função para obter timestamp atual em epoch
get_timestamp_epoch() {
    date +%s
}

#-------------------------------------------------------------------------------
# FUNÇÃO PRINCIPAL DO SCRIPT
#-------------------------------------------------------------------------------

main() {
    local start_time=$(get_timestamp_epoch)
    local total_pdb_count=0
    local successful_backups=0
    local failed_backups=0
    
    log_header "================================================================================"
    log_header "INÍCIO DO PROCESSO DE BACKUP ORACLE DATA PUMP"
    log_header "================================================================================"
    log_header "Ambiente: ${ENVIRONMENT_TAG}"
    log_header "Oracle Home: ${ORACLE_HOME}"
    log_header "Oracle SID: ${ORACLE_SID}"
    log_header "Modo DRY-RUN: ${DRY_RUN_MODE}"
    log_header "Diretório Base: ${BACKUP_BASE_DIR}"
    log_header "NFS Mount Point: ${NFS_MOUNT_POINT}"
    log_header "PDBs a serem backupados:"
    
    # --- 1. VALIDAÇÃO INICIAL ---
    log_header "--- PASSO 1: Validação Inicial ---"
    
    validate_oracle_environment || exit 1
    
    # --- 2. CHECK DE LOCK DE EXECUÇÃO ---
    log_header "--- PASSO 2: Verificação de Lock de Execução ---"
    
    check_execution_lock || exit 1
    
    create_execution_lock
    
    # --- 3. VERIFICAÇÃO DE ESPAÇO EM DISCO ---
    log_header "--- PASSO 3: Verificação de Espaço em Disco ---"
    
    check_disk_space "${RETENTION_DAYS}GB" || exit 1
    
    # --- 4. CRIAÇÃO DE DIRETÓRIOS ---
    log_header "--- PASSO 4: Criação de Diretórios ---"
    
    create_directories
    
    # --- 5. DESCOBERTA DE PDBs ---
    log_header "--- PASSO 5: Descoberta de PDBs ---"
    
    local pdb_list=$(discover_pdbs) || exit 1
    
    if [ -z "${pdb_list}" ]; then
        log_header "AVISO: Nenhum PDB ativo encontrado para backup"
        send_notification "SUCESSO" "Nenhum PDB ativo encontrado para backup"
        
        # Gerar métricas finais
        local end_time=$(get_timestamp_epoch)
        local duration=$(calculate_duration "${start_time}" "${end_time}")
        generate_metrics "${start_time}" "${end_time}" "${duration}" 0 0
        
        release_execution_lock
        exit 0
    fi
    
    log_header "PDBs identificados: ${pdb_list}"
    
    # --- 6. EXECUÇÃO DO BACKUP PARA CADA PDB ---
    log_header "--- PASSO 6: Execução de Backups ---"
    
    IFS=' ' read -ra pdb_array <<< "${pdb_list}"
    
    for pdb in "${pdb_array[@]}"; do
        # Limpar espaços extras
        pdb=$(echo "$pdb" | xargs)
        
        if [ -z "$pdb" ]; then
            continue
        fi
        
        log_header "--------------------------------------------------------------------------------"
        log_header "Iniciando backup do PDB: ${pdb}"
        
        # Executar backup com retry automático
        if ! backup_pdb "${pdb}" "${MAX_RETRIES}"; then
            failed_backups=$((failed_backups + 1))
        else
            successful_backups=$((successful_backups + 1))
        fi
        
        total_pdb_count=$((total_pdb_count + 1))
    done
    
    log_header "--------------------------------------------------------------------------------"
    log_header "Resumo de Backups:"
    log_header "Total de PDBs: ${total_pdb_count}"
    log_header "Sucessos: ${successful_backups}"
    log_header "Falhas: ${failed_backups}"
    
    # --- 7. ROTAÇÃO DE LOGS ---
    log_header "--- PASSO 7: Rotação de Logs ---"
    
    rotate_logs
    
    # --- 8. COMPRESSÃO ADICIONAL (OPCIONAL) ---
    log_header "--- PASSO 8: Compressão Adicional (opcional) ---"
    
    if [ "${COMPRESS_DUMPS:-false}" = "true" ]; then
        compress_dumps "${BACKUP_BASE_DIR}/dumps"
    fi
    
    # --- 9. REMOÇÃO DE DIRECTORY OBJECT (OPCIONAL) ---
    log_header "--- PASSO 9: Limpeza Oracle ---"
    
    # Remover DIRECTORY object se foi criado durante este backup
    local directory_name="DATA_PUMP_DIR"
    remove_directory_object "${directory_name}"
    
    # --- 10. GERAÇÃO DE MÉTRICAS ---
    log_header "--- PASSO 10: Geração de Métricas ---"
    
    local end_time=$(get_timestamp_epoch)
    local duration=$(calculate_duration "${start_time}" "${end_time}")
    
    generate_metrics "${start_time}" "${end_time}" "${duration}" \
        "${successful_backups}" "${failed_backups}"
    
    # --- 11. ENVIO DE NOTIFICAÇÃO FINAL ---
    log_header "--- PASSO 11: Envio de Notificação Final ---"
    
    local status="SUCESSO"
    local message=""
    
    if [ "${failed_backups}" -gt 0 ]; then
        status="PARCIAL SUCESSO"
        message="${successful_backups} PDBs backupados com sucesso, ${failed_backups} falharam."
    else
        message="${total_pdb_count} PDBs backupados com sucesso."
    fi
    
    send_notification "${status}" "${message}"
    
    # --- 12. LIBERAÇÃO DE LOCK ---
    log_header "--- PASSO 12: Finalização ---"
    
    release_execution_lock
    
    log_header "================================================================================"
    log_header "PROCESSO DE BACKUP FINALIZADO COM SUCESSO"
    log_header "================================================================================"
    
    # Exibir métricas finais
    if [ -f "${METRICS_FILE}" ]; then
        log_header "Métricas detalhadas:"
        cat "${METRICS_FILE}" | sed 's/^/  /'
    fi
    
    return 0
}

#-------------------------------------------------------------------------------
# PONTOS DE ENTRADA DO SCRIPT
#-------------------------------------------------------------------------------

# Verificar argumentos de linha de comando
if [ "$#" -eq 1 ]; then
    case "${1}" in
        --dry-run|-n)
            DRY_RUN_MODE=true
            log_header "Modo DRY-RUN ativado - Nenhum backup será executado"
            ;;
        *)
            log_header "Argumento inválido: ${1}"
            exit 1
            ;;
    esac
fi

# Executar função principal
main "$@"
