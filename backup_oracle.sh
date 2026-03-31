#!/bin/bash
# =================================================================================
# SCRIPT: backup_oracle.sh
# DESCRIÇÃO: Realiza backup lógico (Datapump) de todos os PDBs abertos em um
#            Oracle Database 19c/21c, separando individualmente cada banco,
#            com rotação de logs por quantidade e cópia para storage NFS.
# USO: ./backup_oracle.sh [--config <ARQUIVO>] [--pdb <NOME_PDB>]
#      --config : Arquivo de configuração (default: backup_oracle.conf no mesmo diretório)
#      --pdb    : Executa backup apenas do PDB especificado (sobrescreve config)
# REQUISITOS: Oracle Home configurado, permissões SYSDBA, expdp disponível
# =================================================================================

set -euo pipefail

# --- Diretório do script e configuração ---

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE=""

load_config() {
    local config_path="$1"

    if [ ! -f "${config_path}" ]; then
        echo "ERRO: Arquivo de configuração não encontrado: ${config_path}" >&2
        exit 1
    fi

    source "${config_path}"

    # Aplicar PATH do Oracle após source
    export PATH="${ORACLE_HOME}/bin:${PATH}"

    # Validar variáveis obrigatórias
    local required_vars=("ORACLE_HOME" "ORACLE_SID" "ORA_CONN" "PDB_TARGET" "BACKUP_BASE" "RETENTION_DAYS" "LOG_MAX_COUNT" "DP_PARALLEL" "DP_COMPRESS")
    for var in "${required_vars[@]}"; do
        if [ -z "${!var:-}" ]; then
            echo "ERRO: Variável obrigatória não definida no config: ${var}" >&2
            exit 1
        fi
    done

    if [ "${PDB_TARGET}" = "LIST" ]; then
        if [ ${#PDB_LIST[@]} -eq 0 ]; then
            echo "ERRO: PDB_TARGET='LIST' mas PDB_LIST está vazio." >&2
            exit 1
        fi
    fi
}

# --- Variáveis de controle ---

SCRIPT_NAME="$(basename "$0")"
DATE_STAMP="$(date +%Y%m%d_%H%M%S)"
SCRIPT_PID=$$
CDB_DIR=""
LOG_DIR=""
LOG_FILE=""

# Contadores de resultado
TOTAL_PDBS=0
SUCCESS_COUNT=0
FAIL_COUNT=0
FAIL_LIST=""

# --- Funções utilitárias ---

log() {
    local level="$1"
    shift
    local msg="$*"
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"
    if [ -n "${LOG_FILE:-}" ] && [ -d "$(dirname "${LOG_FILE}")" ]; then
        echo "[${timestamp}] [${level}] ${msg}" | tee -a "${LOG_FILE}"
    else
        echo "[${timestamp}] [${level}] ${msg}"
    fi
}

log_info()  { log "INFO"  "$@"; }
log_warn()  { log "WARN"  "$@"; }
log_error() { log "ERROR" "$@"; }

cleanup_on_exit() {
    local exit_code=$?
    if [ ${exit_code} -ne 0 ]; then
        log_error "Script encerrado com código de erro: ${exit_code}"
    fi
    log_info "Finalizando script (PID: ${SCRIPT_PID})"
}

trap cleanup_on_exit EXIT
trap 'log_warn "Recebido SIGINT. Encerrando..."; exit 130' INT
trap 'log_warn "Recebido SIGTERM. Encerrando..."; exit 143' TERM

check_prerequisites() {
    log_info "Verificando pré-requisitos..."

    # Oracle Home
    if [ ! -d "${ORACLE_HOME}" ]; then
        log_error "ORACLE_HOME não encontrado: ${ORACLE_HOME}"
        exit 1
    fi

    # expdp disponível
    if ! command -v expdp &>/dev/null; then
        log_error "expdp não encontrado no PATH. Verifique ORACLE_HOME."
        exit 1
    fi

    # sqlplus disponível
    if ! command -v sqlplus &>/dev/null; then
        log_error "sqlplus não encontrado no PATH. Verifique ORACLE_HOME."
        exit 1
    fi

    # Testar conexão com o banco
    local test_conn
    test_conn=$(sqlplus -s "${ORA_CONN}" <<'EOSQL' 2>&1
SET HEADING OFF FEEDBACK OFF PAGESIZE 0
SELECT 'OK' FROM dual;
EXIT;
EOSQL
    )

    if [[ "${test_conn}" != *"OK"* ]]; then
        log_error "Falha na conexão com o banco de dados."
        log_error "Saída: ${test_conn}"
        exit 1
    fi
    log_info "Conexão com banco verificada com sucesso."

    # Criar diretórios necessários
    mkdir -p "${LOG_DIR}"
    log_info "Diretório de logs: ${LOG_DIR}"
}

get_pdb_list() {
    log_info "Descobrindo PDBs em modo READ WRITE..."

    local pdb_list
    pdb_list=$(sqlplus -s "${ORA_CONN}" <<'EOSQL'
SET HEADING OFF FEEDBACK OFF PAGESIZE 0 TRIM ON
SELECT name FROM v$pdbs WHERE name != 'PDB$SEED' AND open_mode = 'READ WRITE' ORDER BY name;
EXIT;
EOSQL
    )

    # Limpar espaços em branco e linhas vazias
    pdb_list=$(echo "${pdb_list}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | grep -v '^$')

    if [ -z "${pdb_list}" ]; then
        log_warn "Nenhum PDB em modo READ WRITE encontrado."
        echo ""
        return
    fi

    echo "${pdb_list}"
}

create_pdb_directory() {
    local pdb_name="$1"
    local pdb_dir="${CDB_DIR}/${pdb_name}"

    mkdir -p "${pdb_dir}"

    # Criar directory object no Oracle para o Datapump
    local dir_name="DIR_BKP_$(echo "${pdb_name}" | tr '[:lower:]' '[:upper:]')"

    sqlplus -s "${ORA_CONN}" <<EOSQL
WHENEVER SQLERROR EXIT SQL.SQLCODE
ALTER SESSION SET CONTAINER=${pdb_name};
CREATE OR REPLACE DIRECTORY ${dir_name} AS '${pdb_dir}';
GRANT READ, WRITE ON DIRECTORY ${dir_name} TO PUBLIC;
EXIT;
EOSQL

    if [ $? -ne 0 ]; then
        log_error "Falha ao criar directory object ${dir_name} no PDB ${pdb_name}."
        return 1
    fi

    echo "${dir_name}"
}

backup_pdb() {
    local pdb_name="$1"
    local pdb_dir="${CDB_DIR}/${pdb_name}"
    local dir_name="DIR_BKP_$(echo "${pdb_name}" | tr '[:lower:]' '[:upper:]')"
    local dump_file="${pdb_name}_${DATE_STAMP}_%U.dmp"
    local dump_log="${pdb_name}_${DATE_STAMP}.log"

    log_info "--- Iniciando backup Datapump do PDB: ${pdb_name} ---"

    TOTAL_PDBS=$((TOTAL_PDBS + 1))

    # Criar directory object
    if ! create_pdb_directory "${pdb_name}"; then
        FAIL_COUNT=$((FAIL_COUNT + 1))
        FAIL_LIST="${FAIL_LIST} ${pdb_name}"
        return 1
    fi

    # Montar parâmetros do expdp
    local expdp_params=(
        "${ORA_CONN}"
        "DIRECTORY=${dir_name}"
        "DUMPFILE=${dump_file}"
        "LOGFILE=${dump_log}"
        "FULL=Y"
        "PARALLEL=${DP_PARALLEL}"
        "FILESIZE=5G"
    )

    # Adicionar compressão se configurada
    if [ "${DP_COMPRESS}" != "NONE" ]; then
        expdp_params+=("COMPRESSION=${DP_COMPRESS}")
    fi

    # Executar expdp
    local expdp_start
    expdp_start=$(date +%s)

    log_info "Executando: expdp ${pdb_name} (paralelo: ${DP_PARALLEL}, compressão: ${DP_COMPRESS})"

    if expdp "${expdp_params[@]}" >> "${LOG_FILE}" 2>&1; then
        local expdp_end
        expdp_end=$(date +%s)
        local duration=$((expdp_end - expdp_start))
        log_info "Backup do PDB ${pdb_name} concluído em ${duration}s."
        log_info "Arquivos em: ${pdb_dir}"

        # Listar arquivos gerados
        local file_count
        file_count=$(find "${pdb_dir}" -name "${pdb_name}_${DATE_STAMP}*" -type f | wc -l)
        local total_size
        total_size=$(du -sh "${pdb_dir}" 2>/dev/null | cut -f1)
        log_info "PDB ${pdb_name}: ${file_count} arquivo(s), tamanho total: ${total_size}"

        SUCCESS_COUNT=$((SUCCESS_COUNT + 1))
        return 0
    else
        log_error "Falha no backup Datapump do PDB ${pdb_name}."
        FAIL_COUNT=$((FAIL_COUNT + 1))
        FAIL_LIST="${FAIL_LIST} ${pdb_name}"
        return 1
    fi
}

rotate_logs() {
    local pdb_name="$1"
    local pdb_dir="${CDB_DIR}/${pdb_name}"

    # Rotacionar logs do Datapump no diretório do PDB
    local log_count
    log_count=$(find "${pdb_dir}" -name "*.log" -type f 2>/dev/null | wc -l)

    if [ "${log_count}" -gt "${LOG_MAX_COUNT}" ]; then
        local remove_count=$((log_count - LOG_MAX_COUNT))
        log_info "Rotacionando logs do PDB ${pdb_name}: removendo ${remove_count} log(s) antigo(s) (máximo: ${LOG_MAX_COUNT})."
        find "${pdb_dir}" -name "*.log" -type f -printf '%T@ %p\n' 2>/dev/null \
            | sort -n \
            | head -n "${remove_count}" \
            | awk '{print $2}' \
            | xargs rm -f
    fi

    # Rotacionar logs gerais do script
    local script_log_count
    script_log_count=$(find "${LOG_DIR}" -maxdepth 1 -name "backup_*.log" -type f 2>/dev/null | wc -l)

    if [ "${script_log_count}" -gt "${LOG_MAX_COUNT}" ]; then
        local remove_count=$((script_log_count - LOG_MAX_COUNT))
        log_info "Rotacionando logs do script: removendo ${remove_count} log(s) antigo(s)."
        find "${LOG_DIR}" -maxdepth 1 -name "backup_*.log" -type f -printf '%T@ %p\n' 2>/dev/null \
            | sort -n \
            | head -n "${remove_count}" \
            | awk '{print $2}' \
            | xargs rm -f
    fi
}

cleanup_old_backups() {
    local base_dir="$1"
    local label="$2"

    if [ ! -d "${base_dir}" ]; then
        return
    fi

    log_info "Limpando backups com mais de ${RETENTION_DAYS} dias em ${label}..."

    local removed
    removed=$(find "${base_dir}" -maxdepth 2 -type d -name "*_*" -mtime +${RETENTION_DAYS} -exec rm -rf {} \; -print 2>/dev/null | wc -l)

    # Limpar dumps individuais também
    removed=$((removed + $(find "${base_dir}" -maxdepth 3 -type f \( -name "*.dmp" -o -name "*.dmp.gz" \) -mtime +${RETENTION_DAYS} -exec rm -f {} \; -print 2>/dev/null | wc -l)))

    log_info "Limpeza em ${label}: ${removed} item(ns) removido(s)."
}

copy_to_nfs() {
    if [ -z "${NFS_MOUNT}" ]; then
        log_info "NFS não configurado. Pulando cópia."
        return 0
    fi

    if ! mountpoint -q "${NFS_MOUNT}" 2>/dev/null; then
        log_warn "NFS (${NFS_MOUNT}) não está montado. Pulando cópia."
        return 1
    fi

    local nfs_dest="${NFS_MOUNT}/${ORACLE_SID}"
    mkdir -p "${nfs_dest}"

    log_info "Copiando backups para NFS: ${nfs_dest}"

    # Copiar apenas arquivos da execução atual
    for pdb_dir in "${CDB_DIR}"/*/; do
        local pdb_name
        pdb_name="$(basename "${pdb_dir}")"

        # Pular diretório de logs
        if [ "${pdb_name}" = "logs" ]; then
            continue
        fi

        local nfs_pdb_dir="${nfs_dest}/${pdb_name}"
        mkdir -p "${nfs_pdb_dir}"

        # Copiar arquivos da execução atual
        find "${pdb_dir}" -maxdepth 1 -name "*${DATE_STAMP}*" -type f -exec cp -v {} "${nfs_pdb_dir}/" \; 2>/dev/null
    done

    log_info "Cópia para NFS concluída."
}

send_notification() {
    if [ -z "${NOTIFY_EMAIL}" ]; then
        return
    fi

    local subject=""
    local body=""

    if [ "${FAIL_COUNT}" -eq 0 ]; then
        subject="[OK] Backup Oracle ${ORACLE_SID} - ${DATE_STAMP}"
    else
        subject="[FALHA] Backup Oracle ${ORACLE_SID} - ${DATE_STAMP}"
    fi

    body="Resumo do Backup Datapump - ${ORACLE_SID}
Data: $(date '+%Y-%m-%d %H:%M:%S')
PDBs processados: ${TOTAL_PDBS}
Sucesso: ${SUCCESS_COUNT}
Falhas: ${FAIL_COUNT}
Falhas:${FAIL_LIST:- Nenhuma}
Log: ${LOG_FILE}
"

    if command -v mail &>/dev/null; then
        echo "${body}" | mail -s "${subject}" "${NOTIFY_EMAIL}"
        log_info "Notificação enviada para ${NOTIFY_EMAIL}."
    else
        log_warn "Comando 'mail' não disponível. Notificação não enviada."
    fi
}

print_summary() {
    log_info "================================================================="
    log_info "RESUMO DA EXECUÇÃO"
    log_info "================================================================="
    log_info "CDB:              ${ORACLE_SID}"
    log_info "Data:             $(date '+%Y-%m-%d %H:%M:%S')"
    log_info "PDBs processados: ${TOTAL_PDBS}"
    log_info "Sucesso:          ${SUCCESS_COUNT}"
    log_info "Falhas:           ${FAIL_COUNT}"
    if [ -n "${FAIL_LIST}" ]; then
        log_info "PDBs com falha:   ${FAIL_LIST}"
    fi
    log_info "Log completo:     ${LOG_FILE}"
    log_info "================================================================="
}

# --- Fluxo principal ---

main() {
    # Parse de argumentos
    while [ $# -gt 0 ]; do
        case "$1" in
            --config)
                CONFIG_FILE="$2"
                shift 2
                ;;
            --pdb)
                PDB_TARGET="$2"
                shift 2
                ;;
            *)
                echo "ERRO: Argumento desconhecido: $1" >&2
                echo "Uso: ${SCRIPT_NAME} [--config <ARQUIVO>] [--pdb <NOME_PDB>]" >&2
                exit 1
                ;;
        esac
    done

    # Resolver caminho do config
    if [ -z "${CONFIG_FILE}" ]; then
        CONFIG_FILE="${SCRIPT_DIR}/backup_oracle.conf"
    fi

    # Carregar configuração
    load_config "${CONFIG_FILE}"

    # Inicializar diretórios (dependem do config)
    CDB_DIR="${BACKUP_BASE}/${ORACLE_SID}"
    LOG_DIR="${CDB_DIR}/logs"
    LOG_FILE="${LOG_DIR}/backup_${DATE_STAMP}.log"

    log_info "================================================================="
    log_info "INICIANDO BACKUP DATAPUMP - Oracle CDB: ${ORACLE_SID}"
    log_info "PID: ${SCRIPT_PID}"
    log_info "Config: ${CONFIG_FILE}"
    log_info "================================================================="

    # 1. Verificar pré-requisitos
    check_prerequisites

    # 2. Obter lista de PDBs
    local pdb_list
    if [ "${PDB_TARGET}" = "ALL" ]; then
        pdb_list=$(get_pdb_list)
        if [ -z "${pdb_list}" ]; then
            log_info "Nenhum PDB para processar. Encerrando."
            exit 0
        fi
    elif [ "${PDB_TARGET}" = "LIST" ]; then
        # Usar lista explícita do config
        pdb_list=$(printf '%s\n' "${PDB_LIST[@]}")
        log_info "Usando lista de PDBs do config: ${PDB_LIST[*]}"
    else
        # Validar se o PDB existe e está aberto
        local pdb_check
        pdb_check=$(sqlplus -s "${ORA_CONN}" <<EOSQL
SET HEADING OFF FEEDBACK OFF PAGESIZE 0
SELECT CASE WHEN EXISTS (
    SELECT 1 FROM v\$pdbs WHERE name = UPPER('${PDB_TARGET}') AND open_mode = 'READ WRITE'
) THEN 'OK' ELSE 'NOK' END FROM dual;
EXIT;
EOSQL
        )
        pdb_check=$(echo "${pdb_check}" | tr -d '[:space:]')

        if [ "${pdb_check}" != "OK" ]; then
            log_error "PDB '${PDB_TARGET}' não encontrado ou não está em modo READ WRITE."
            exit 1
        fi
        pdb_list="${PDB_TARGET}"
    fi

    log_info "PDBs para backup: $(echo ${pdb_list} | tr '\n' ' ')"

    # 3. Executar backup de cada PDB
    for pdb_name in ${pdb_list}; do
        if backup_pdb "${pdb_name}"; then
            rotate_logs "${pdb_name}"
        else
            log_warn "Continuando com próximo PDB após falha em ${pdb_name}..."
        fi
    done

    # 4. Copiar para NFS
    copy_to_nfs

    # 5. Limpeza de backups antigos
    cleanup_old_backups "${CDB_DIR}" "local"
    if mountpoint -q "${NFS_MOUNT}" 2>/dev/null; then
        cleanup_old_backups "${NFS_MOUNT}/${ORACLE_SID}" "NFS"
    fi

    # 6. Rotação de logs do script
    rotate_logs "script"

    # 7. Relatório final
    print_summary

    # 8. Notificação
    send_notification

    if [ "${FAIL_COUNT}" -gt 0 ]; then
        exit 1
    fi

    exit 0
}

main "$@"
