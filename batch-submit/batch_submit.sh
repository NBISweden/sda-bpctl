#!/usr/bin/env bash

set -uo pipefail

# Exit code of submit_dataset.sh: dataset submitted, but the reply to the conversation failed
EXIT_REPLY_FAILED=3
# Exit code of submit_dataset.sh: production submission started, but could not be confirmed
EXIT_SUBMIT_UNVERIFIED=4

# The logs contain the output of the validator: keep them readable by the owner only
umask 077

# ------------------------------------------------------------------------------
# Usage / Help Function
# ------------------------------------------------------------------------------
usage() {
    echo "Usage: $0 [--dry-run] [--force] LIST_FILE"
    echo ""
    echo "  --dry-run  Only validate each dataset: read the uploader from the ticket and run the"
    echo "             validator with --dry-run. Nothing is submitted and no reply is sent."
    echo "  --force    Also submit datasets whose folder already has a dataset_id.txt (submitted"
    echo "             before). Without it they are refused, so they never get a second id."
    echo ""
    echo "  LIST_FILE  File with one dataset per line, '|' delimited:"
    echo "             DATASET_FOLDER|CONVERSATION_ID[|MAIL_UPLOADER|MAIL_UPLOADER_NAME]"
    echo ""
    echo "  Empty lines and lines starting with '#' are ignored."
    echo "  Each dataset is submitted with submit_dataset.sh inside ./DATASET_FOLDER"
    echo "  (created if missing) and its output is logged to"
    echo "  ./DATASET_FOLDER/submit_dataset.log"
    echo ""
    echo "  CONVERSATION_ID (required) is the ticket conversation of the uploader (the number in"
    echo "  https://tickets.nbis.se/conversation/<ID>). It is passed to submit_dataset.sh (-c), which"
    echo "  reads the uploader's email and name from the customer of that conversation, and replies"
    echo "  to it and adds the tag 'validation successful' once validation has passed and the"
    echo "  dataset is submitted."
    echo "  MAIL_UPLOADER and MAIL_UPLOADER_NAME (optional) replace the email and the name from the"
    echo "  ticket, e.g. when the uploader is not the person who wrote the ticket."
    echo "  Export TICKET_USER_ID (your agent id, the number in"
    echo "  https://tickets.nbis.se/users/profile/<id>). TICKET_MAILBOX_ID defaults to 2 and"
    echo "  TICKET_API_KEY is read from vault if it is not set."
    echo ""
    echo "  Before the first dataset the prerequisites are checked (s3cmd, vault login, kubectl,"
    echo "  KUBECONFIG, ACCESS_TOKEN). A missing ~/.sda/s3cmd-bp-master-inbox.conf is created from vault."
    echo ""
    echo "Example LIST_FILE:"
    echo "  DATASET_AAAAAAA|889"
    echo "  DATASET_BBBBBBB|890|bbbbbbbbb.bbbbbb@dummy.com|Other User"
    exit 1
}

DRY_RUN=0
FORCE=0
LIST_FILE=""
for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY_RUN=1 ;;
        --force) FORCE=1 ;;
        -h|--help) usage ;;
        -*) echo "[-] Error: unknown option '$arg'." >&2; usage ;;
        *)
            if [[ -n "$LIST_FILE" ]]; then
                echo "[-] Error: give only one LIST_FILE." >&2
                usage
            fi
            LIST_FILE="$arg"
            ;;
    esac
done
[[ -n "$LIST_FILE" ]] || usage

if [[ ! -f "$LIST_FILE" ]]; then
    echo "[-] Error: List file '$LIST_FILE' not found." >&2
    exit 1
fi

# Absolute path, since each submission runs after cd into the dataset folder
SCRIPT_PATH=$(cd "$(dirname "$0")" && pwd)
SUBMIT_SCRIPT="${SCRIPT_PATH}/submit_dataset.sh"
if [[ ! -f "$SUBMIT_SCRIPT" ]]; then
    echo "[-] Error: Script not found: $SUBMIT_SCRIPT" >&2
    exit 1
fi

# Check the prerequisites once, before the first dataset (tools, vault login, KUBECONFIG,
# credentials; missing credential files are created from vault)
# Every row has a conversation id, so the ticket settings are always checked
precheck_args=(-p -t)
mode_args=()
if [[ $DRY_RUN -eq 1 ]]; then
    mode_args+=(-v)
    precheck_args+=(-v)
    echo "[batch] DRY RUN: datasets are only validated; nothing is submitted, no reply is sent."
fi
if [[ $FORCE -eq 1 ]]; then
    mode_args+=(-f)
fi
echo "[batch] Checking prerequisites..."
if ! bash "$SUBMIT_SCRIPT" "${precheck_args[@]}" < /dev/null; then
    echo "[-] Error: prerequisites are not met. Nothing was submitted." >&2
    exit 1
fi

trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

WORK_DIR="$PWD"
SUCCEEDED=()
FAILED=()
REPLY_FAILED=()
UNVERIFIED=()
REPLIED=()

# ------------------------------------------------------------------------------
# Process Each Dataset
# ------------------------------------------------------------------------------
# Read from fd 3 so that commands inside the loop cannot consume the list file
line_no=0
while IFS='|' read -r DATASET_FOLDER CONVERSATION_ID MAIL_UPLOADER MAIL_UPLOADER_NAME _ <&3 || [[ -n "${DATASET_FOLDER:-}" ]]; do
    line_no=$((line_no + 1))
    DATASET_FOLDER=$(trim "${DATASET_FOLDER:-}")
    MAIL_UPLOADER=$(trim "${MAIL_UPLOADER:-}")
    MAIL_UPLOADER_NAME=$(trim "${MAIL_UPLOADER_NAME:-}")
    CONVERSATION_ID=$(trim "${CONVERSATION_ID:-}")

    # Skip empty and comment lines
    if [[ -z "$DATASET_FOLDER" || "$DATASET_FOLDER" == \#* ]]; then
        DATASET_FOLDER=""
        continue
    fi

    if [[ ! "$CONVERSATION_ID" =~ ^[0-9]+$ ]]; then
        echo "[-] Line ${line_no}: CONVERSATION_ID '${CONVERSATION_ID}' for '${DATASET_FOLDER}' is missing or not a number (format: DATASET_FOLDER|CONVERSATION_ID[|MAIL_UPLOADER|MAIL_UPLOADER_NAME]). Skipping." >&2
        FAILED+=("${DATASET_FOLDER} (line ${line_no}: missing or invalid CONVERSATION_ID)")
        DATASET_FOLDER=""
        continue
    fi

    if [[ -n "$MAIL_UPLOADER" && "$MAIL_UPLOADER" != *@* ]]; then
        echo "[-] Line ${line_no}: MAIL_UPLOADER '${MAIL_UPLOADER}' for '${DATASET_FOLDER}' is not an email address. Skipping." >&2
        FAILED+=("${DATASET_FOLDER} (line ${line_no}: invalid MAIL_UPLOADER)")
        DATASET_FOLDER=""
        continue
    fi

    echo "=========================================================================="
    if [[ $DRY_RUN -eq 1 ]]; then
        echo " [batch] Validating (dry run) ${DATASET_FOLDER} (conversation #${CONVERSATION_ID})"
    else
        echo " [batch] Submitting ${DATASET_FOLDER} (conversation #${CONVERSATION_ID})"
    fi
    echo "=========================================================================="

    mkdir -p "${WORK_DIR}/${DATASET_FOLDER}"
    LOG_FILE="${WORK_DIR}/${DATASET_FOLDER}/submit_dataset.log"

    submit_args=(-d "$DATASET_FOLDER" -c "$CONVERSATION_ID" ${mode_args[@]+"${mode_args[@]}"})
    if [[ -n "$MAIL_UPLOADER" ]]; then
        submit_args+=(-m "$MAIL_UPLOADER")
    fi
    if [[ -n "$MAIL_UPLOADER_NAME" ]]; then
        submit_args+=(-n "$MAIL_UPLOADER_NAME")
    fi

    # Run in a subshell so that cd and failures do not affect the batch loop
    (
        cd "${WORK_DIR}/${DATASET_FOLDER}" &&
        bash "$SUBMIT_SCRIPT" "${submit_args[@]}"
    ) < /dev/null 2>&1 | tee "$LOG_FILE"
    rc=${PIPESTATUS[0]}

    if [[ $rc -eq 0 && $DRY_RUN -eq 1 ]]; then
        echo "[+] ${DATASET_FOLDER}: passed validation (dry run)."
        SUCCEEDED+=("${DATASET_FOLDER}")
    elif [[ $rc -eq 0 ]]; then
        echo "[+] ${DATASET_FOLDER}: submitted successfully."
        SUCCEEDED+=("${DATASET_FOLDER}")
        REPLIED+=("${DATASET_FOLDER} (conversation #${CONVERSATION_ID})")
    elif [[ $rc -eq $EXIT_SUBMIT_UNVERIFIED ]]; then
        echo "[-] ${DATASET_FOLDER}: production submission started but NOT confirmed; no reply sent. Do NOT submit again. See ${LOG_FILE}" >&2
        UNVERIFIED+=("${DATASET_FOLDER} (conversation #${CONVERSATION_ID}, log: ${LOG_FILE})")
    elif [[ $rc -eq $EXIT_REPLY_FAILED ]]; then
        echo "[-] ${DATASET_FOLDER}: submitted, but the reply to conversation #${CONVERSATION_ID} FAILED. See ${LOG_FILE}" >&2
        SUCCEEDED+=("${DATASET_FOLDER}")
        REPLY_FAILED+=("${DATASET_FOLDER} (conversation #${CONVERSATION_ID})")
    else
        echo "[-] ${DATASET_FOLDER}: submission FAILED (exit code ${rc}). See ${LOG_FILE}" >&2
        FAILED+=("${DATASET_FOLDER} (exit code ${rc}, log: ${LOG_FILE})")
    fi
    DATASET_FOLDER=""
done 3< "$LIST_FILE"

# ------------------------------------------------------------------------------
# Summary Report
# ------------------------------------------------------------------------------
echo ""
echo "=========================================================================="
if [[ $DRY_RUN -eq 1 ]]; then
    echo " Batch DRY RUN summary (nothing was submitted, no reply was sent)"
    echo "=========================================================================="
    echo "Passed validation (${#SUCCEEDED[@]}):"
else
    echo " Batch submission summary"
    echo "=========================================================================="
    echo "Succeeded (${#SUCCEEDED[@]}):"
fi
for ds in ${SUCCEEDED[@]+"${SUCCEEDED[@]}"}; do
    echo "    + $ds"
done
echo "Failed (${#FAILED[@]}):"
for ds in ${FAILED[@]+"${FAILED[@]}"}; do
    echo "    - $ds"
done
echo "Replied to conversation (${#REPLIED[@]}):"
for ds in ${REPLIED[@]+"${REPLIED[@]}"}; do
    echo "    + $ds"
done
echo "Submission started but NOT confirmed, no reply sent; check by hand (${#UNVERIFIED[@]}):"
for ds in ${UNVERIFIED[@]+"${UNVERIFIED[@]}"}; do
    echo "    - $ds"
done
echo "Submitted, but reply FAILED (${#REPLY_FAILED[@]}):"
for ds in ${REPLY_FAILED[@]+"${REPLY_FAILED[@]}"}; do
    echo "    - $ds"
done

if [[ ${#FAILED[@]} -gt 0 || ${#REPLY_FAILED[@]} -gt 0 || ${#UNVERIFIED[@]} -gt 0 ]]; then
    exit 1
fi
