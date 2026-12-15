#!/usr/bin/env bash
# Re-send the three ingestion notification mails (BigPicture submission, REMS,
# uploader) for datasets that were fixed after their first notification, with
# `bpctl mail --resend`: the subjects start with "Updated: " and each mail says
# that it replaces the earlier one.
#
# For each dataset the script rebuilds what `bpctl mail` needs in
# <OUTDIR>/<DATASET_FOLDER>/:
#   config.yaml                          USER_ID, DATASET_ID, DATASET_FOLDER, MAIL_UPLOADER* (no token)
#   data/<DATASET_FOLDER>-stableIDs.txt  every file mapped to the dataset (database)
#   data/xml/dataset.txt, policy.txt     METADATA/dataset.xml and policy.xml from the archive
#   data/xml/rems.txt                    PRIVATE/rems.xml from the private metadata bucket
#   rendered/*.html                      the three mails as they will be sent
# The organisation name comes from PRIVATE/organisation.xml, the uploader's
# email and name from the ticket (or from the list file).
#
# Nothing is sent unless --send is given. Without it the script prepares every
# dataset and runs `bpctl mail --resend --dry-run`, which renders the mails and
# checks the attachments. Check rendered/*.html and data/ before sending.
# A dataset whose mails were sent gets <OUTDIR>/<DATASET_FOLDER>/sent.ok and is
# skipped by later runs, so a re-run never mails the same dataset twice.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

usage() {
    cat <<EOF
Usage: $0 -l LIST_FILE [options]

  -l LIST_FILE     One dataset per line:
                     DATASET_FOLDER|DATASET_ID|CONVERSATION_ID|MAIL_UPLOADER|MAIL_UPLOADER_NAME
                   CONVERSATION_ID is the ticket (https://tickets.nbis.se/conversation/<ID>);
                   the uploader's email and name are read from its customer. MAIL_UPLOADER
                   and MAIL_UPLOADER_NAME replace the values from the ticket; give both
                   when there is no ticket. Empty lines and lines starting with '#' are
                   ignored.
  -o OUTDIR        Working directory (default: ./resend_mails)
  -bpctl PATH      bpctl binary that supports 'mail --resend' (default: bpctl in PATH)
  -tools DIR       my-sda-tools scripts directory, for retrieve_c4ghfile_using_fileid.sh
                   (default: \$MY_SDA_TOOLS, else $REPO_ROOT/../my-sda-tools/scripts)
  -namespace NS    Kubernetes namespace (default: sda-prod)
  -db-service SVC  Postgres service to read from (default: svc/postgres-cluster-ro)
  -private-bucket B  Bucket with the PRIVATE folders (default: metadata-2024-01)
  --send           Send the mails (asks once for confirmation)
  -y               With --send: do not ask
  -h               Show this help

Requirements: kubectl (prod), vault login, s3cmd with ~/.sda/s3cmd-bp-master-private.conf
and the archive configs used by retrieve_c4ghfile_using_fileid.sh, crypt4gh, xmllint,
python3 (ticket lookup), and a machine that can reach the SMTP server (mail.nbis.se:587).
EOF
    exit 1
}

LIST_FILE=""
OUTDIR="./resend_mails"
BPCTL="bpctl"
TOOLS="${MY_SDA_TOOLS:-$REPO_ROOT/../my-sda-tools/scripts}"
NAMESPACE="sda-prod"
DB_SERVICE="svc/postgres-cluster-ro"
PRIVATE_BUCKET="metadata-2024-01"
S3CMD_PRIVATE="${S3CMD_PRIVATE:-$HOME/.sda/s3cmd-bp-master-private.conf}"
MAIL_SECRET="sda-bpctl-mail"
SEND=false
ASSUME_YES=false

while [[ $# -gt 0 ]]; do
    case $1 in
        -l) LIST_FILE="${2:-}"; shift 2 ;;
        -o) OUTDIR="${2:-}"; shift 2 ;;
        -bpctl) BPCTL="${2:-}"; shift 2 ;;
        -tools) TOOLS="${2:-}"; shift 2 ;;
        -namespace) NAMESPACE="${2:-}"; shift 2 ;;
        -db-service) DB_SERVICE="${2:-}"; shift 2 ;;
        -private-bucket) PRIVATE_BUCKET="${2:-}"; shift 2 ;;
        --send) SEND=true; shift ;;
        -y) ASSUME_YES=true; shift ;;
        -h|--help) usage ;;
        *) echo "Unknown option: $1" >&2; usage ;;
    esac
done
[[ -n "$LIST_FILE" && -f "$LIST_FILE" ]] || { echo "Error: give an existing list file with -l" >&2; usage; }
[[ -n "$OUTDIR" ]] || usage

die() { echo "[-] Error: $*" >&2; exit 1; }

# ---------------------------------------------------------------- prerequisites
KUBECONFIG="${KUBECONFIG:-$HOME/.sda/kubeconfig_bp.yaml}"
[[ -s "$KUBECONFIG" ]] || unset KUBECONFIG   # fall back to the current kubectl context
[[ -n "${KUBECONFIG:-}" ]] && export KUBECONFIG

for tool in kubectl vault s3cmd crypt4gh xmllint python3; do
    command -v "$tool" >/dev/null 2>&1 || die "$tool not found in PATH"
done
# absolute path: bpctl runs inside each dataset's directory
if [[ "$BPCTL" == */* ]]; then
    [[ -x "$BPCTL" ]] || die "bpctl not found: $BPCTL"
    BPCTL="$(cd "$(dirname "$BPCTL")" && pwd)/$(basename "$BPCTL")"
else
    BPCTL=$(command -v "$BPCTL") || die "bpctl not found in PATH"
fi
grep -q -- '--resend' <<< "$("$BPCTL" mail --help 2>&1)" \
    || die "$BPCTL has no 'mail --resend'; build sda-bpctl from the feat/mail-resend branch (go build -o bpctl .) and pass it with -bpctl"
[[ -f "$TOOLS/retrieve_c4ghfile_using_fileid.sh" ]] \
    || die "retrieve_c4ghfile_using_fileid.sh not found in $TOOLS; give the my-sda-tools scripts directory with -tools"
[[ -f "$S3CMD_PRIVATE" ]] || die "s3cmd config $S3CMD_PRIVATE not found"
vault token lookup >/dev/null 2>&1 || die "not logged in to vault (vault login ...)"
kubectl -n "$NAMESPACE" get "$DB_SERVICE" >/dev/null 2>&1 || die "kubectl cannot see $DB_SERVICE in $NAMESPACE (context, VPN?)"

# crypt4gh: python (stdin/stdout, --sk) or go (-s/-f) command line
if [[ "$(crypt4gh generate 2>&1)" != *"the required flag"* ]]; then
    c4gh_decrypt() { crypt4gh decrypt --sk "$1" < "$2" > "$3"; }
else
    c4gh_decrypt() { local t; t=$(mktemp -d) && cp "$2" "$t/f.c4gh" && crypt4gh decrypt -s "$1" -f "$t/f.c4gh" && mv "$t/f" "$3"; rm -rf "$t"; }
fi

# Private key and passphrase for the PRIVATE files: owner-only temp file, removed on exit
WORK_TMP=$(mktemp -d)
trap 'rm -rf "$WORK_TMP"; unset C4GH_PASSPHRASE MAIL_PASSWORD TICKET_API_KEY' EXIT
C4GH_KEY="$WORK_TMP/c4gh.sec.pem"
(umask 077 && vault kv get -field=private_key bp-secrets/crypt4gh > "$C4GH_KEY") && [[ -s "$C4GH_KEY" ]] \
    || die "could not read the crypt4gh key from vault (bp-secrets/crypt4gh)"
C4GH_PASSPHRASE=$(vault kv get -field=password bp-secrets/crypt4gh) || die "could not read the crypt4gh passphrase from vault"
export C4GH_PASSPHRASE

# The sender address is needed even for a dry run (the mails are built with it)
MAIL_ADDRESS=$(kubectl -n "$NAMESPACE" get secret "$MAIL_SECRET" -o jsonpath='{.data.MAIL_ADDRESS}' | base64 --decode) \
    && [[ -n "$MAIL_ADDRESS" ]] || die "could not read MAIL_ADDRESS from secret $MAIL_SECRET"
export MAIL_ADDRESS

TICKET_API_KEY=""
get_ticket_key() {
    [[ -n "$TICKET_API_KEY" ]] && return 0
    TICKET_API_KEY=$(vault kv get -field=apikey bp-secrets/bp-tickets) && [[ -n "$TICKET_API_KEY" ]] \
        || { echo "[-] could not read the ticket API key from vault (bp-secrets/bp-tickets)" >&2; return 1; }
    export TICKET_API_KEY
}

# Read-only query, values passed as psql variables; retried on a replica recovery conflict.
run_sql() {
    local out err attempt=0 sql
    sql=$(cat)
    err=$(mktemp)
    while :; do
        if out=$(printf '%s\n' "$sql" | kubectl -n "$NAMESPACE" exec -i "$DB_SERVICE" -c postgres -- \
                psql -X -q -tA -F '|' -v ON_ERROR_STOP=1 -U postgres -d sda "$@" 2> "$err"); then
            rm -f "$err"
            [[ -n "$out" ]] && printf '%s\n' "$out"
            return 0
        fi
        if grep -q 'conflict with recovery' "$err" && (( attempt < 3 )); then
            attempt=$((attempt + 1)); sleep $((attempt * 5)); continue
        fi
        cat "$err" >&2; rm -f "$err"
        return 1
    done
}

# ---------------------------------------------------------------- prepare one dataset
# Prints the uploader line for the summary on success; any problem returns 1.
prepare() {
    local folder="$1" acc="$2" conv="$3" email="$4" name="$5"
    local dir="$OUTDIR/$folder"
    mkdir -p "$dir/data/xml" "$dir/private" "$dir/archive"
    rm -f "$dir"/rendered/*.html

    # files mapped to the dataset
    local rows
    rows=$(run_sql -v acc="$acc" <<'SQL'
SELECT f.stable_id, f.submission_file_path, f.submission_user, f.id, f.created_at
FROM sda.datasets d
    JOIN sda.file_dataset fd ON fd.dataset_id = d.id
    JOIN sda.files f ON f.id = fd.file_id
WHERE d.stable_id = :'acc'
ORDER BY f.submission_file_path, f.created_at;
SQL
) || { echo "[-] $folder: database query failed" >&2; return 1; }
    [[ -n "$rows" ]] || { echo "[-] $folder: no files are mapped to $acc" >&2; return 1; }
    printf '%s\n' "$rows" > "$dir/dataset_files.txt"

    local n_files n_users user bad
    n_files=$(wc -l < "$dir/dataset_files.txt" | tr -d ' ')
    n_users=$(cut -d'|' -f3 "$dir/dataset_files.txt" | sort -u | wc -l | tr -d ' ')
    [[ "$n_users" -eq 1 ]] || { echo "[-] $folder: files of $acc belong to $n_users users" >&2; return 1; }
    user=$(head -1 "$dir/dataset_files.txt" | cut -d'|' -f3)
    bad=$(awk -F'|' -v f="$folder/" 'index($2, f) != 1 || $1 == ""' "$dir/dataset_files.txt" | head -3)
    [[ -z "$bad" ]] || { echo "[-] $folder: files of $acc outside the folder or without a stable ID: $bad" >&2; return 1; }
    awk -F'|' '{print $1 " " $2}' "$dir/dataset_files.txt" > "$dir/data/$folder-stableIDs.txt"

    # dataset.xml and policy.xml from the archive (the newest mapped copy)
    local x id
    for x in dataset policy; do
        id=$(awk -F'|' -v p="$folder/METADATA/$x.xml.c4gh" '$2 == p {id = $4} END {print id}' "$dir/dataset_files.txt")
        [[ -n "$id" ]] || { echo "[-] $folder: METADATA/$x.xml is not mapped to $acc" >&2; return 1; }
        if ! bash "$TOOLS/retrieve_c4ghfile_using_fileid.sh" -outdir "$dir/archive" "$id" > "$dir/archive/$x.log" 2>&1 \
                || [[ ! -s "$dir/archive/$id" ]]; then
            echo "[-] $folder: could not fetch METADATA/$x.xml ($id), see $dir/archive/$x.log" >&2; return 1
        fi
        mv -f "$dir/archive/$id" "$dir/data/xml/$x.txt"
        rm -f "$dir/archive/$id.bak.c4gh"
    done
    grep -qF "$acc" "$dir/data/xml/dataset.txt" \
        || { echo "[-] $folder: the archived dataset.xml does not contain $acc" >&2; return 1; }

    # rems.xml and organisation.xml from the private bucket
    local user_us="${user//@/_}" prefix key want
    prefix="s3://$PRIVATE_BUCKET/$user_us/$acc/$folder/PRIVATE/"
    s3cmd -c "$S3CMD_PRIVATE" ls "$prefix" < /dev/null > "$dir/private/listing.txt" 2> "$dir/private/listing.err" \
        || { echo "[-] $folder: could not list $prefix" >&2; return 1; }
    for want in rems organisation; do
        key=$(awk '{print $NF}' "$dir/private/listing.txt" | awk -v w="$want" '{n = $0; sub(/.*\//, "", n); if (tolower(n) == w ".xml.c4gh") print}' | head -1)
        [[ -n "$key" ]] || { echo "[-] $folder: no PRIVATE/$want.xml in $prefix" >&2; return 1; }
        s3cmd -c "$S3CMD_PRIVATE" get --force "$key" "$dir/private/$want.xml.c4gh" < /dev/null > /dev/null 2>&1 \
            && c4gh_decrypt "$C4GH_KEY" "$dir/private/$want.xml.c4gh" "$dir/private/$want.xml" \
            && [[ -s "$dir/private/$want.xml" ]] \
            || { echo "[-] $folder: could not fetch or decrypt $key" >&2; return 1; }
        rm -f "$dir/private/$want.xml.c4gh"
    done
    cp -f "$dir/private/rems.xml" "$dir/data/xml/rems.txt"
    local org
    org=$(xmllint --xpath "//ORGANISATION_SET/ORGANISATION/NAME/text()" "$dir/private/organisation.xml" 2>/dev/null)
    [[ -n "$org" ]] || { echo "[-] $folder: no organisation name in organisation.xml" >&2; return 1; }

    # uploader: from the ticket, replaced by the list file's values
    if [[ -n "$conv" ]]; then
        get_ticket_key || return 1
        local customer t_email t_name
        customer=$(python3 "$SCRIPT_DIR/send_email_through_bptickets.py" --customer "$conv" < /dev/null) \
            || { echo "[-] $folder: could not read the customer of conversation #$conv" >&2; return 1; }
        IFS=$'\t' read -r t_email t_name <<< "$customer"
        email="${email:-$t_email}"
        name="${name:-$t_name}"
    fi
    [[ -n "$email" && -n "$name" ]] || { echo "[-] $folder: no uploader email or name (give a ticket or both values)" >&2; return 1; }
    [[ "$email" == *@*.* ]] || { echo "[-] $folder: '$email' does not look like an email address" >&2; return 1; }

    # config.yaml without any secret: bpctl mail needs no API token
    (umask 077 && cat > "$dir/config.yaml") <<EOF
USER_ID: "$user"
DATASET_ID: "$acc"
DATASET_FOLDER: "$folder"
MAIL_UPLOADER: "$email"
MAIL_UPLOADER_NAME: "$name"
MAIL_UPLOADER_ORGANIZATION_NAME: "$org"
EOF

    # render all three mails and check the attachments, send nothing
    if ! (cd "$dir" && "$BPCTL" mail --resend --dry-run -c config.yaml -d data --save-rendered rendered) > "$dir/dry_run.log" 2>&1; then
        echo "[-] $folder: bpctl mail --dry-run failed, see $dir/dry_run.log" >&2; return 1
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$folder" "$acc" "$n_files" "$name <$email>" "$org" "$user"
}

# ---------------------------------------------------------------- main
mkdir -p "$OUTDIR"
SUMMARY="$OUTDIR/summary.tsv"
printf 'folder\taccession\tfiles\tuploader\torganisation\tsubmission_user\n' > "$SUMMARY"
ready=()
failed=()
skipped=()

while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ -z "${line//[[:space:]]/}" || "$line" == \#* ]] && continue
    IFS='|' read -r folder acc conv email name <<< "$line"
    folder="${folder//[[:space:]]/}"; acc="${acc//[[:space:]]/}"; conv="${conv//[[:space:]]/}"
    email="${email//[[:space:]]/}"
    name="$(printf '%s' "${name:-}" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
    if [[ ! "$folder" =~ ^DATASET_ || ! "$acc" =~ ^aa-Dataset- ]]; then
        echo "[-] bad line (need DATASET_FOLDER|DATASET_ID|...): $line" >&2; failed+=("$line"); continue
    fi
    if [[ -n "$conv" && ! "$conv" =~ ^[0-9]+$ ]]; then
        echo "[-] $folder: CONVERSATION_ID must be a number: $conv" >&2; failed+=("$folder"); continue
    fi
    if [[ -f "$OUTDIR/$folder/sent.ok" ]]; then
        echo "[=] $folder: already sent ($(cat "$OUTDIR/$folder/sent.ok")), skipped"; skipped+=("$folder"); continue
    fi
    echo "[*] $folder ($acc)"
    if info=$(prepare "$folder" "$acc" "$conv" "$email" "$name"); then
        printf '%s\n' "$info" >> "$SUMMARY"
        echo "[+] $folder: ready: $(printf '%s\n' "$info" | awk -F'\t' '{print $3 " files | " $4 " | " $5}')"
        ready+=("$folder")
    else
        failed+=("$folder")
    fi
done < "$LIST_FILE"

echo
echo "Prepared: ${#ready[@]}, failed: ${#failed[@]}, already sent: ${#skipped[@]}"
column -t -s $'\t' "$SUMMARY"
for f in ${failed[@]+"${failed[@]}"}; do echo "  FAILED: $f"; done

if [[ "$SEND" != true ]]; then
    echo
    echo "Dry run only. Check $OUTDIR/<DATASET_FOLDER>/rendered/*.html and data/, then run again with --send."
    [[ ${#failed[@]} -eq 0 ]] || exit 1
    exit 0
fi
[[ ${#ready[@]} -gt 0 ]] || { echo "Nothing to send."; exit 1; }

echo
echo "About to send 3 mails each (BigPicture submission, REMS, uploader) for ${#ready[@]} dataset(s), from $MAIL_ADDRESS."
if [[ "$ASSUME_YES" != true ]]; then
    { : </dev/tty; } 2>/dev/null || die "no terminal to confirm; pass -y"
    read -r -p "Type 'send' to continue: " answer </dev/tty || die "no answer"
    [[ "$answer" == "send" ]] || { echo "Aborted."; exit 1; }
fi

MAIL_PASSWORD=$(kubectl -n "$NAMESPACE" get secret "$MAIL_SECRET" -o jsonpath='{.data.MAIL_PASSWORD}' | base64 --decode) \
    && [[ -n "$MAIL_PASSWORD" ]] || die "could not read MAIL_PASSWORD from secret $MAIL_SECRET"
export MAIL_PASSWORD

sent=()
send_failed=()
for folder in "${ready[@]}"; do
    dir="$OUTDIR/$folder"
    if (cd "$dir" && "$BPCTL" mail --resend -c config.yaml -d data --save-rendered rendered) > "$dir/send.log" 2>&1; then
        date '+%Y-%m-%d %H:%M:%S' > "$dir/sent.ok"
        echo "[+] $folder: sent"
        sent+=("$folder")
    else
        # bpctl sends BigPicture, REMS, then Submitter and stops at the first
        # failure; "mail sent" lines show which ones went out before it
        done_n=$(grep -c 'mail sent' "$dir/send.log")
        rest=$(printf 'BigPicture\nREMS\nSubmitter\n' | tail -n +$((done_n + 1)) | paste -sd, -)
        echo "[-] $folder: sending failed after $done_n of 3 mails, see $dir/send.log" >&2
        echo "    to send the rest: (cd $dir && $BPCTL mail --resend -c config.yaml -d data --recipients $rest)" >&2
        send_failed+=("$folder")
    fi
done

echo
echo "Sent: ${#sent[@]}, failed: ${#send_failed[@]}. Copies of every mail are in the $MAIL_ADDRESS mailbox (BCC)."
for f in ${send_failed[@]+"${send_failed[@]}"}; do echo "  FAILED: $f (no sent.ok; check $OUTDIR/$f/send.log before re-running)"; done
[[ ${#send_failed[@]} -eq 0 && ${#failed[@]} -eq 0 ]]
