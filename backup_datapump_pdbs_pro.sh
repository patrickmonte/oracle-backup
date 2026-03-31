#!/usr/bin/env bash
#
# Backup Oracle Data Pump para ambientes multitenant (CDB/PDB)
# - Descobre PDBs dinamicamente ou usa PDB_LIST
# - Faz export FULL por PDB com retry
# - Mantem logs centralizados e por PDB
# - Opcionalmente comprime dumps com gzip
# - Replica para NFS via rsync
# - Envia notificacoes por e-mail e webhook
# - Gera resumo final com metricas

set -eEuo pipefail

SCRIPT_NAME="$(basename "$0")"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ -f "${SCRIPT_DIR}/.env" ]]; then
  # shellcheck disable=SC1091
  source "${SCRIPT_DIR}/.env"
fi

: "${BASE_DIR:=/backup/oracle/datapump}"
: "${ORACLE_HOME:=}"
: "${ORACLE_SID:=}"
: "${LOG_DIR:=${BASE_DIR}/logs}"
: "${DUMP_DIR:=${BASE_DIR}/dumps}"
: "${ARCHIVE_DIR:=${BASE_DIR}/archive}"
: "${NFS_MOUNT:=/mnt/nfs_backup}"
: "${NFS_SUBDIR:=oracle_datapump}"
: "${RETENTION_DAYS:=7}"
: "${PARALLEL:=4}"
: "${RETRY_COUNT:=3}"
: "${RETRY_DELAY_SECONDS:=30}"
: "${DISK_SPACE_THRESHOLD_PCT:=80}"
: "${ENABLE_GZIP:=false}"
: "${DRY_RUN:=false}"
: "${ENV_TAG:=PRD}"
: "${LOCK_FILE:=/tmp/datapump_backup.lock}"
: "${ORACLE_DIRECTORY_NAME:=DATA_PUMP_DIR}"
: "${DATA_PUMP_USER:=system}"
: "${DATA_PUMP_PASSWORD:=}"
: "${DATA_PUMP_CONNECT_STRING:=}"
: "${EMAIL_ENABLED:=false}"
: "${EMAIL_TO:=}"
: "${MAIL_SUBJECT_PREFIX:=[DATAPUMP BACKUP]}"
: "${MAIL_COMMAND:=mailx}"
: "${WEBHOOK_ENABLED:=false}"
: "${WEBHOOK_URL:=}"
: "${SQLPLUS_BIN:=sqlplus}"
: "${EXPDP_BIN:=expdp}"
: "${RSYNC_BIN:=rsync}"
: "${DATE_FORMAT:=%Y%m%d_%H%M%S}"
: "${PATH:=${PATH:-/usr/bin:/bin}}"

export PATH

RUN_TS="$(date +"${DATE_FORMAT}")"
RUN_DATE="${RUN_TS%%_*}"
HOSTNAME_SHORT="$(hostname -s 2>/dev/null || hostname)"
MAIN_LOG="${LOG_DIR}/backup_datapump_${RUN_TS}.log"
SUMMARY_FILE="${LOG_DIR}/backup_datapump_${RUN_TS}.summary"

TOTAL_START_EPOCH=0
TOTAL_END_EPOCH=0
TOTAL_PDBS=0
SUCCESS_COUNT=0
FAILURE_COUNT=0
SKIPPED_COUNT=0

declare -a SUCCESS_PDBS=()
declare -a FAILED_PDBS=()
declare -a SKIPPED_PDBS=()
declare -a SUMMARY_LINES=()

log() {
  local level="$1"
  shift
  local message="$*"
  local ts
  ts="$(date '+%Y-%m-%d %H:%M:%S')"
  mkdir -p "${LOG_DIR}"
  printf '%s [%s] %s\n' "${ts}" "${level}" "${message}" | tee -a "${MAIN_LOG}"
}

die() {
  log "ERROR" "$*"
  send_notifications "FAILURE" "$*" || true
  exit 1
}

run_cmd() {
  if [[ "${DRY_RUN}" == "true" ]]; then
    log "DRYRUN" "$*"
    return 0
  fi
  "$@"
}

ensure_command() {
  local cmd="$1"
  command -v "${cmd}" >/dev/null 2>&1 || die "Comando obrigatorio nao encontrado: ${cmd}"
}

bool_is_true() {
  [[ "${1,,}" == "true" || "${1}" == "1" || "${1,,}" == "yes" ]]
}

seconds_to_hms() {
  local total="$1"
  printf '%02d:%02d:%02d' "$((total / 3600))" "$(((total % 3600) / 60))" "$((total % 60))"
}

acquire_lock() {
  exec 200>"${LOCK_FILE}" || die "Nao foi possivel abrir lock file ${LOCK_FILE}"
  if ! flock -n 200; then
    die "Ja existe outra execucao em andamento para ${SCRIPT_NAME}"
  fi
  echo "$$" 1>&200
}

discover_oracle_env() {
  if [[ -z "${ORACLE_HOME:-}" && -f /etc/oratab ]]; then
    ORACLE_HOME="$(awk -F: -v sid="${ORACLE_SID:-}" '$1 == sid && $0 !~ /^#/ {print $2; exit}' /etc/oratab)"
    export ORACLE_HOME
  fi

  if [[ -z "${ORACLE_SID:-}" && -f /etc/oratab ]]; then
    ORACLE_SID="$(awk -F: '$1 !~ /^#/ && NF >= 2 {print $1; exit}' /etc/oratab)"
    export ORACLE_SID
  fi

  [[ -n "${ORACLE_HOME:-}" ]] || die "ORACLE_HOME nao definido e nao encontrado em /etc/oratab"
  [[ -n "${ORACLE_SID:-}" ]] || die "ORACLE_SID nao definido e nao encontrado em /etc/oratab"

  export PATH="${ORACLE_HOME}/bin:${PATH}"
  SQLPLUS_BIN="${ORACLE_HOME}/bin/sqlplus"
  EXPDP_BIN="${ORACLE_HOME}/bin/expdp"

  ensure_command "${SQLPLUS_BIN}"
  ensure_command "${EXPDP_BIN}"
  ensure_command "${RSYNC_BIN}"
  ensure_command mountpoint
  ensure_command flock

  log "INFO" "Ambiente Oracle detectado: ORACLE_SID=${ORACLE_SID}, ORACLE_HOME=${ORACLE_HOME}"
}

setup_directories() {
  run_cmd mkdir -p "${LOG_DIR}" "${DUMP_DIR}" "${ARCHIVE_DIR}"
}

sqlplus_sysdba() {
  local sql="$1"
  if [[ "${DRY_RUN}" == "true" ]]; then
    log "DRYRUN" "sqlplus -s / as sysdba"
    return 0
  fi

  "${SQLPLUS_BIN}" -s / as sysdba <<EOF
SET HEADING OFF FEEDBACK OFF VERIFY OFF PAGESIZE 0 LINESIZE 32767 TRIMSPOOL ON TERMOUT OFF ECHO OFF
WHENEVER SQLERROR EXIT SQL.SQLCODE
${sql}
EXIT;
EOF
}

get_cdb_name() {
  local cdb_name
  if [[ "${DRY_RUN}" == "true" ]]; then
    echo "${ORACLE_SID}"
    return 0
  fi

  cdb_name="$("${SQLPLUS_BIN}" -s / as sysdba <<'EOF'
SET HEADING OFF FEEDBACK OFF VERIFY OFF PAGESIZE 0 LINESIZE 32767 TRIMSPOOL ON TERMOUT OFF ECHO OFF
WHENEVER SQLERROR EXIT SQL.SQLCODE
SELECT SYS_CONTEXT('USERENV','DB_NAME') FROM dual;
EXIT;
EOF
)"
  echo "${cdb_name}" | awk 'NF {gsub(/^[[:space:]]+|[[:space:]]+$/, ""); print; exit}'
}

get_pdbs() {
  if [[ -n "${PDB_LIST:-}" ]]; then
    printf '%s\n' ${PDB_LIST}
    return 0
  fi

  if [[ "${DRY_RUN}" == "true" ]]; then
    printf '%s\n' "PDB1" "PDB2"
    return 0
  fi

  "${SQLPLUS_BIN}" -s / as sysdba <<'EOF' | awk 'NF {gsub(/^[[:space:]]+|[[:space:]]+$/, ""); print}'
SET HEADING OFF FEEDBACK OFF VERIFY OFF PAGESIZE 0 LINESIZE 32767 TRIMSPOOL ON TERMOUT OFF ECHO OFF
WHENEVER SQLERROR EXIT SQL.SQLCODE
SELECT name
FROM v$pdbs
WHERE open_mode = 'READ WRITE'
  AND name <> 'PDB$SEED'
ORDER BY name;
EXIT;
EOF
}

validate_configuration() {
  [[ -n "${DATA_PUMP_USER}" ]] || die "DATA_PUMP_USER nao pode ficar vazio"
  [[ -n "${DATA_PUMP_PASSWORD}" ]] || die "DATA_PUMP_PASSWORD nao informado"

  if bool_is_true "${EMAIL_ENABLED}"; then
    [[ -n "${EMAIL_TO}" ]] || die "EMAIL_ENABLED=true exige EMAIL_TO"
    ensure_command "${MAIL_COMMAND}"
  fi

  if bool_is_true "${WEBHOOK_ENABLED}"; then
    [[ -n "${WEBHOOK_URL}" ]] || die "WEBHOOK_ENABLED=true exige WEBHOOK_URL"
    ensure_command curl
  fi

  [[ "${PARALLEL}" =~ ^[0-9]+$ ]] || die "PARALLEL deve ser numerico"
  [[ "${RETENTION_DAYS}" =~ ^[0-9]+$ ]] || die "RETENTION_DAYS deve ser numerico"
  [[ "${RETRY_COUNT}" =~ ^[0-9]+$ ]] || die "RETRY_COUNT deve ser numerico"
  [[ "${RETRY_DELAY_SECONDS}" =~ ^[0-9]+$ ]] || die "RETRY_DELAY_SECONDS deve ser numerico"
  [[ "${DISK_SPACE_THRESHOLD_PCT}" =~ ^[0-9]+$ ]] || die "DISK_SPACE_THRESHOLD_PCT deve ser numerico"
}

check_disk_space() {
  local path="$1"
  local threshold="$2"
  local usage

  usage="$(df -P "${path}" | awk 'NR == 2 {gsub("%", "", $5); print $5}')"
  [[ -n "${usage}" ]] || die "Nao foi possivel validar uso de disco em ${path}"

  if (( usage >= threshold )); then
    die "Uso de disco em ${path} esta em ${usage}% e excede o limite de ${threshold}%"
  fi

  log "INFO" "Espaco em disco validado em ${path}: ${usage}% utilizado"
}

check_nfs_mount() {
  if ! mountpoint -q "${NFS_MOUNT}"; then
    die "Ponto de montagem NFS indisponivel: ${NFS_MOUNT}"
  fi
  log "INFO" "NFS validado em ${NFS_MOUNT}"
}

build_connect_string() {
  local pdb_name="$1"
  if [[ -n "${DATA_PUMP_CONNECT_STRING}" ]]; then
    printf '%s' "${DATA_PUMP_USER}/${DATA_PUMP_PASSWORD}@${DATA_PUMP_CONNECT_STRING}/${pdb_name}"
  else
    printf '%s' "${DATA_PUMP_USER}/${DATA_PUMP_PASSWORD}@${pdb_name}"
  fi
}

send_email() {
  local subject="$1"
  local body="$2"
  if ! bool_is_true "${EMAIL_ENABLED}"; then
    return 0
  fi
  if [[ "${DRY_RUN}" == "true" ]]; then
    log "DRYRUN" "email para ${EMAIL_TO}: ${subject}"
    return 0
  fi
  printf '%s\n' "${body}" | "${MAIL_COMMAND}" -s "${subject}" "${EMAIL_TO}" || log "WARN" "Falha ao enviar e-mail"
}

send_webhook() {
  local body="$1"
  if ! bool_is_true "${WEBHOOK_ENABLED}"; then
    return 0
  fi
  if [[ "${DRY_RUN}" == "true" ]]; then
    log "DRYRUN" "webhook para ${WEBHOOK_URL}"
    return 0
  fi
  curl -fsS -X POST -H "Content-type: application/json" \
    --data "{\"text\":\"${body//$'\n'/\\n}\"}" \
    "${WEBHOOK_URL}" >/dev/null || log "WARN" "Falha ao enviar webhook"
}

send_notifications() {
  local status="$1"
  local detail="$2"
  local subject="${MAIL_SUBJECT_PREFIX} [${ENV_TAG}] [${status}] ${HOSTNAME_SHORT}/${ORACLE_SID}"
  send_email "${subject}" "${detail}"
  send_webhook "${subject}\n${detail}"
}

rotate_logs() {
  if [[ "${DRY_RUN}" == "true" ]]; then
    log "DRYRUN" "find ${LOG_DIR} -type f -mtime +${RETENTION_DAYS} -delete"
    return 0
  fi
  find "${LOG_DIR}" -type f -mtime +"${RETENTION_DAYS}" -delete
  find "${ARCHIVE_DIR}" -mindepth 1 -maxdepth 1 -type d -mtime +"${RETENTION_DAYS}" -exec rm -rf {} +
}

escape_sql_literal() {
  printf "%s" "$1" | sed "s/'/''/g"
}

configure_data_pump_directory() {
  local fs_path="$1"
  local escaped_path
  escaped_path="$(escape_sql_literal "${fs_path}")"

  log "INFO" "Configurando DIRECTORY ${ORACLE_DIRECTORY_NAME} para ${fs_path}"

  if [[ "${DRY_RUN}" == "true" ]]; then
    log "DRYRUN" "CREATE OR REPLACE DIRECTORY ${ORACLE_DIRECTORY_NAME} AS '${escaped_path}'"
    return 0
  fi

  sqlplus_sysdba "
CREATE OR REPLACE DIRECTORY ${ORACLE_DIRECTORY_NAME} AS '${escaped_path}';
GRANT READ, WRITE ON DIRECTORY ${ORACLE_DIRECTORY_NAME} TO ${DATA_PUMP_USER};
" >/dev/null
}

trim_local_pdb_history() {
  local pdb_dir="$1"
  if [[ "${DRY_RUN}" == "true" ]]; then
    log "DRYRUN" "manter apenas o backup local mais recente em ${pdb_dir}"
    return 0
  fi

  local keep_dir
  keep_dir="$(find "${pdb_dir}" -mindepth 1 -maxdepth 1 -type d | sort | tail -n 1)"
  while IFS= read -r old_dir; do
    [[ -z "${old_dir}" ]] && continue
    [[ "${old_dir}" == "${keep_dir}" ]] && continue
    rm -rf "${old_dir}"
  done < <(find "${pdb_dir}" -mindepth 1 -maxdepth 1 -type d | sort)
}

compress_dump_files() {
  local target_dir="$1"
  if ! bool_is_true "${ENABLE_GZIP}"; then
    return 0
  fi

  local file
  while IFS= read -r -d '' file; do
    if [[ "${DRY_RUN}" == "true" ]]; then
      log "DRYRUN" "gzip -f ${file}"
    else
      gzip -f "${file}"
    fi
  done < <(find "${target_dir}" -maxdepth 1 -type f -name '*.dmp' -print0)
}

rsync_to_nfs() {
  local source_dir="$1"
  local target_dir="$2"

  run_cmd mkdir -p "${target_dir}"

  if [[ "${DRY_RUN}" == "true" ]]; then
    log "DRYRUN" "${RSYNC_BIN} -av --progress ${source_dir}/ ${target_dir}/"
    return 0
  fi

  "${RSYNC_BIN}" -av --progress "${source_dir}/" "${target_dir}/" >>"${MAIN_LOG}" 2>&1
}

file_size_bytes() {
  local target="$1"
  local total
  total="$(find "${target}" -maxdepth 1 -type f \( -name '*.dmp' -o -name '*.dmp.gz' \) -printf '%s\n' 2>/dev/null | awk '{sum += $1} END {print sum + 0}')"
  printf '%s' "${total:-0}"
}

export_one_pdb() {
  local pdb_name="$1"
  local pdb_start pdb_end elapsed attempt rc size_bytes
  local pdb_dir="${DUMP_DIR}/${pdb_name}"
  local run_dir="${pdb_dir}/${RUN_TS}"
  local log_file="${run_dir}/${pdb_name}_${RUN_TS}.log"
  local dump_pattern="${pdb_name}_${RUN_TS}_%U.dmp"
  local connect_string
  local nfs_target="${NFS_MOUNT}/${NFS_SUBDIR}/${ENV_TAG}/${ORACLE_SID}/${pdb_name}/${RUN_TS}"

  pdb_start="$(date +%s)"
  run_cmd mkdir -p "${run_dir}"

  connect_string="$(build_connect_string "${pdb_name}")"

  rc=1
  for attempt in $(seq 1 "${RETRY_COUNT}"); do
    log "INFO" "Iniciando backup do PDB ${pdb_name} (tentativa ${attempt}/${RETRY_COUNT})"
    configure_data_pump_directory "${run_dir}"

    if [[ "${DRY_RUN}" == "true" ]]; then
      log "DRYRUN" "${EXPDP_BIN} '${DATA_PUMP_USER}/******@${pdb_name}' FULL=Y COMPRESSION=ALL PARALLEL=${PARALLEL} DIRECTORY=${ORACLE_DIRECTORY_NAME} DUMPFILE=${dump_pattern} LOGFILE=$(basename "${log_file}")"
      rc=0
    else
      if (
        "${EXPDP_BIN}" "${connect_string}" \
          FULL=Y \
          COMPRESSION=ALL \
          PARALLEL="${PARALLEL}" \
          DIRECTORY="${ORACLE_DIRECTORY_NAME}" \
          DUMPFILE="${dump_pattern}" \
          LOGFILE="$(basename "${log_file}")"
      ) >>"${MAIN_LOG}" 2>&1; then
        rc=0
      else
        rc=$?
      fi
    fi

    if [[ ${rc} -eq 0 ]]; then
      log "INFO" "Backup do PDB ${pdb_name} concluido com sucesso"
      break
    fi

    log "WARN" "Falha no backup do PDB ${pdb_name} na tentativa ${attempt} (rc=${rc})"
    if (( attempt < RETRY_COUNT )); then
      sleep "${RETRY_DELAY_SECONDS}"
    fi
  done

  if [[ ${rc} -ne 0 ]]; then
    pdb_end="$(date +%s)"
    elapsed="$((pdb_end - pdb_start))"
    FAILURE_COUNT=$((FAILURE_COUNT + 1))
    FAILED_PDBS+=("${pdb_name}")
    SUMMARY_LINES+=("PDB=${pdb_name};STATUS=FAILURE;DURATION=$(seconds_to_hms "${elapsed}");SIZE_BYTES=0;RUN_DIR=${run_dir}")
    send_notifications "FAILURE" "Falha no backup do PDB ${pdb_name} apos ${RETRY_COUNT} tentativas.\nLog: ${log_file}"
    return 1
  fi

  compress_dump_files "${run_dir}"
  rsync_to_nfs "${run_dir}" "${nfs_target}" || {
    pdb_end="$(date +%s)"
    elapsed="$((pdb_end - pdb_start))"
    FAILURE_COUNT=$((FAILURE_COUNT + 1))
    FAILED_PDBS+=("${pdb_name}")
    SUMMARY_LINES+=("PDB=${pdb_name};STATUS=FAILURE;DURATION=$(seconds_to_hms "${elapsed}");SIZE_BYTES=0;RUN_DIR=${run_dir};DETAIL=RSYNC_FAILED")
    send_notifications "FAILURE" "Backup do PDB ${pdb_name} exportado, mas falhou no rsync para ${nfs_target}.\nLog: ${log_file}"
    return 1
  }

  size_bytes="$(file_size_bytes "${run_dir}")"
  pdb_end="$(date +%s)"
  elapsed="$((pdb_end - pdb_start))"
  SUCCESS_COUNT=$((SUCCESS_COUNT + 1))
  SUCCESS_PDBS+=("${pdb_name}")
  SUMMARY_LINES+=("PDB=${pdb_name};STATUS=SUCCESS;DURATION=$(seconds_to_hms "${elapsed}");SIZE_BYTES=${size_bytes};RUN_DIR=${run_dir};NFS_DIR=${nfs_target}")
  trim_local_pdb_history "${pdb_dir}"
  log "INFO" "PDB ${pdb_name} finalizado em $(seconds_to_hms "${elapsed}") com ${size_bytes} bytes"
  return 0
}

write_summary() {
  local total_elapsed
  total_elapsed="$((TOTAL_END_EPOCH - TOTAL_START_EPOCH))"

  {
    printf 'HOST=%s\n' "${HOSTNAME_SHORT}"
    printf 'ENV_TAG=%s\n' "${ENV_TAG}"
    printf 'ORACLE_SID=%s\n' "${ORACLE_SID}"
    printf 'CDB_NAME=%s\n' "${CDB_NAME}"
    printf 'RUN_TS=%s\n' "${RUN_TS}"
    printf 'TOTAL_PDBS=%s\n' "${TOTAL_PDBS}"
    printf 'SUCCESS_COUNT=%s\n' "${SUCCESS_COUNT}"
    printf 'FAILURE_COUNT=%s\n' "${FAILURE_COUNT}"
    printf 'SKIPPED_COUNT=%s\n' "${SKIPPED_COUNT}"
    printf 'TOTAL_DURATION=%s\n' "$(seconds_to_hms "${total_elapsed}")"
    printf '\n'
    printf '%s\n' "${SUMMARY_LINES[@]}"
  } >"${SUMMARY_FILE}"
}

final_report() {
  local status detail
  if (( FAILURE_COUNT > 0 )); then
    status="FAILURE"
  else
    status="SUCCESS"
  fi

  detail=$(
    cat <<EOF
Execucao: ${RUN_TS}
Host: ${HOSTNAME_SHORT}
Ambiente: ${ENV_TAG}
CDB: ${CDB_NAME}
ORACLE_SID: ${ORACLE_SID}
PDBs processados: ${TOTAL_PDBS}
Sucesso: ${SUCCESS_COUNT}
Falha: ${FAILURE_COUNT}
Ignorados: ${SKIPPED_COUNT}
Duracao total: $(seconds_to_hms "$((TOTAL_END_EPOCH - TOTAL_START_EPOCH))")
Resumo: ${SUMMARY_FILE}
Log principal: ${MAIN_LOG}
EOF
  )

  if (( SUCCESS_COUNT > 0 )); then
    detail="${detail}"$'\n'"PDBs com sucesso: ${SUCCESS_PDBS[*]}"
  fi
  if (( FAILURE_COUNT > 0 )); then
    detail="${detail}"$'\n'"PDBs com falha: ${FAILED_PDBS[*]}"
  fi
  if (( SKIPPED_COUNT > 0 )); then
    detail="${detail}"$'\n'"PDBs ignorados: ${SKIPPED_PDBS[*]}"
  fi

  log "INFO" "${detail//$'\n'/ | }"
  send_notifications "${status}" "${detail}"
}

main() {
  TOTAL_START_EPOCH="$(date +%s)"

  setup_directories
  acquire_lock
  discover_oracle_env
  validate_configuration
  check_disk_space "${BASE_DIR}" "${DISK_SPACE_THRESHOLD_PCT}"
  check_nfs_mount

  CDB_NAME="$(get_cdb_name)"
  log "INFO" "CDB identificada: ${CDB_NAME}"

  mapfile -t PDBS < <(get_pdbs)
  TOTAL_PDBS="${#PDBS[@]}"
  (( TOTAL_PDBS > 0 )) || die "Nenhum PDB aberto em READ WRITE encontrado"

  log "INFO" "PDBs selecionados: ${PDBS[*]}"

  local pdb
  for pdb in "${PDBS[@]}"; do
    if [[ -z "${pdb}" ]]; then
      continue
    fi
    if ! export_one_pdb "${pdb}"; then
      log "ERROR" "Processamento do PDB ${pdb} terminou com falha; seguindo para o proximo"
    fi
  done

  rotate_logs
  TOTAL_END_EPOCH="$(date +%s)"
  write_summary
  final_report

  (( FAILURE_COUNT == 0 ))
}

main "$@"
