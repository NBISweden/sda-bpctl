#!/usr/bin/env bash
#
# Delete the sensitive files of submitted datasets once their ingestion is complete.
#
# batch_submit.sh leaves in each ./DATASET_FOLDER the files needed to resubmit a failed
# ingestion: config.yaml and the rendered k8s job files (they contain the access token),
# and the decrypted metadata (xml-files, bak/, data/xml, PRIVATE). Run this once the
# ingestion job has completed. It keeps the log, the file list, the info file and
# dataset_id.txt (which stops the dataset from being submitted twice).

set -uo pipefail

NAMESPACE="sda-prod"

usage() {
    echo "Usage: $0 [--yes] [--force] LIST_FILE"
    echo ""
    echo "  LIST_FILE  The list file given to batch_submit.sh (only the DATASET_FOLDER column is"
    echo "             used). Run it from the same working directory."
    echo "  --yes      Do not ask before deleting."
    echo "  --force    Also clean datasets whose ingestion job is not complete or cannot be"
    echo "             checked (by default those are skipped)."
    echo ""
    echo "Deleted in each ./DATASET_FOLDER: config.yaml, job.yaml, kustomization.yaml,"
    echo "DATASET_FOLDER.yaml, data/, xml-files/, xsd-files/, PRIVATE/, LANDING_PAGE/, bak/,"
    echo "bp_key.pub, c4gh.sec.pem, general_errors.logs, *.error."
    echo "Kept: submit_dataset.log, submit_production.out, *.filelist.txt, *.info.env, dataset_id.txt."
    exit 1
}

YES=0
FORCE=0
LIST_FILE=""
for arg in "$@"; do
    case "$arg" in
        --yes) YES=1 ;;
        --force) FORCE=1 ;;
        -h|--help) usage ;;
        -*) echo "[-] Error: unknown option '$arg'." >&2; usage ;;
        *)
            [[ -z "$LIST_FILE" ]] || { echo "[-] Error: give only one LIST_FILE." >&2; usage; }
            LIST_FILE="$arg"
            ;;
    esac
done
[[ -n "$LIST_FILE" ]] || usage
[[ -f "$LIST_FILE" ]] || { echo "[-] Error: List file '$LIST_FILE' not found." >&2; exit 1; }

export KUBECONFIG="${KUBECONFIG:-$HOME/.sda/kubeconfig_bp.yaml}"

# Ingestion job state: bpctl names the job after the folder (lower case, '_' -> '-')
job_state() {
    local job succeeded failed
    job=$(printf '%s' "$1" | tr '_' '-' | tr '[:upper:]' '[:lower:]')
    if ! command -v kubectl >/dev/null 2>&1; then
        echo "unknown (kubectl not found)"
        return
    fi
    if ! succeeded=$(kubectl -n "$NAMESPACE" get job "$job" --request-timeout=20s \
            -o jsonpath='{.status.succeeded}' 2>/dev/null); then
        echo "unknown (job ${job} not found or cluster not reachable)"
        return
    fi
    failed=$(kubectl -n "$NAMESPACE" get job "$job" --request-timeout=20s \
        -o jsonpath='{.status.failed}' 2>/dev/null || true)
    if [[ "${succeeded:-0}" -ge 1 ]]; then
        echo "complete"
    elif [[ "${failed:-0}" -ge 1 ]]; then
        echo "failed (job ${job})"
    else
        echo "running (job ${job})"
    fi
}

TO_DELETE=()
CLEAN=()
SKIPPED=()
while IFS='|' read -r ds _ <&3 || [[ -n "${ds:-}" ]]; do
    ds="${ds#"${ds%%[![:space:]]*}"}"
    ds="${ds%"${ds##*[![:space:]]}"}"
    if [[ -z "$ds" || "$ds" == \#* ]]; then
        ds=""
        continue
    fi
    # Only a plain folder name: never follow a path out of the working directory
    if [[ "$ds" == */* || "$ds" == .* ]]; then
        SKIPPED+=("$ds (not a plain folder name)")
        ds=""
        continue
    fi
    if [[ ! -d "$ds" ]]; then
        SKIPPED+=("$ds (no folder ./$ds)")
        ds=""
        continue
    fi

    files=()
    for f in config.yaml job.yaml kustomization.yaml "${ds}.yaml" data xml-files xsd-files \
            PRIVATE LANDING_PAGE bak bp_key.pub c4gh.sec.pem general_errors.logs; do
        [[ -e "$ds/$f" ]] && files+=("$ds/$f")
    done
    for f in "$ds"/*.error; do
        [[ -e "$f" ]] && files+=("$f")
    done
    if [[ ${#files[@]} -eq 0 ]]; then
        CLEAN+=("$ds")
        ds=""
        continue
    fi

    # Keep the job files of a dataset whose ingestion is not complete: they are needed to resubmit
    if [[ -s "$ds/dataset_id.txt" ]]; then
        state=$(job_state "$ds")
        if [[ "$state" != complete && $FORCE -eq 0 ]]; then
            SKIPPED+=("$ds (ingestion ${state}; --force to clean anyway)")
            ds=""
            continue
        fi
    fi
    TO_DELETE+=("${files[@]}")
    ds=""
done 3< "$LIST_FILE"

for ds in ${CLEAN[@]+"${CLEAN[@]}"}; do
    echo "[+] ${ds}: nothing to delete."
done
for ds in ${SKIPPED[@]+"${SKIPPED[@]}"}; do
    echo "[!] Skipped ${ds}"
done
if [[ ${#TO_DELETE[@]} -eq 0 ]]; then
    echo "[+] Nothing to delete."
    exit 0
fi

echo "[+] To delete:"
printf '    %s\n' "${TO_DELETE[@]}"
if [[ $YES -eq 0 ]]; then
    read -r -p "Delete these ${#TO_DELETE[@]} file(s)/folder(s)? [y/N] " answer
    if [[ ! "$answer" =~ ^[Yy]$ ]]; then
        echo "[+] Nothing was deleted."
        exit 0
    fi
fi
rm -rf -- "${TO_DELETE[@]}"
echo "[+] Deleted ${#TO_DELETE[@]} file(s)/folder(s)."
