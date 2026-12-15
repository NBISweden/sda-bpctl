# batch-submit

Submit several BigPicture datasets from the inbox in one go. For each dataset the
scripts read the uploader's name and email from the uploader's ticket, validate the
dataset, submit it for ingestion, then reply to the ticket with a "validation passed"
message and add the tag `validation successful`.

## Get started

### 1. Check that you have these

- Tools in your `PATH`: `s3cmd`, `vault`, `kubectl`, `bpctl`, `xmllint`, `crypt4gh`,
  `jq`, `python3`.
- A vault login: `vault login ...`
- A working kubeconfig. By default `~/.sda/kubeconfig_bp.yaml` is used; set `KUBECONFIG`
  to use another. `kubectl get ns` must work with it. If you have none, create it with
  `cluster_v2/k8s_cluster/scripts/get_kubeconfig.sh` in BigPicture-Deployment.
- `ACCESS_TOKEN`: `export ACCESS_TOKEN=...`, or have the `access_token` line in
  `~/.sda/s3cmd-bp-download.conf` (read automatically).
- Your ticketing agent id, the number in `https://tickets.nbis.se/users/profile/<id>`:

  ```bash
  export TICKET_USER_ID=9
  ```

The scripts check all of this before the first dataset and stop with a clear message if
something is missing, so nothing is submitted by mistake. The s3cmd config
(`~/.sda/s3cmd-bp-master-inbox.conf`) and the ticket API key are fetched from vault
for you, see [Credentials](#credentials).

### 2. Write a list file

One dataset per line: the dataset folder and the ticket number, separated by `|`:

```
DATASET_AAAAAAA|889
DATASET_BBBBBBB|890|bbbbbbbbb.bbbbbb@dummy.com|Other User
# lines starting with # and empty lines are ignored
```

| Field | Meaning |
|---|---|
| `DATASET_FOLDER` | dataset folder name in the inbox |
| `CONVERSATION_ID` | required: the number in `https://tickets.nbis.se/conversation/<ID>`. The uploader's email and name are read from the customer of this ticket. |
| `MAIL_UPLOADER` | optional: uploader's email, replaces the one from the ticket |
| `MAIL_UPLOADER_NAME` | optional: uploader's name, replaces the one from the ticket |

The name from the ticket is cleaned up: tags in brackets or parentheses and digits at
the end of a word are dropped, and "Last, First" becomes "First Last"
(`Doe, Jane [ABCDE]` becomes `Jane Doe`, `Smith, John-1` becomes
`John Smith`). If no name is left, it is made from the email address when that
looks like `first.last@...` (`john.smith@example.org` becomes `John Smith`, with a
`note:` in the log); an address like `info@...` or `jdoe@...` gives no name and the
dataset stops before anything is submitted. Each dataset's log shows the name and email
used (`[+] Uploader: ...`).

Give the last two only when the ticket's customer is not the uploader, or the name in
the ticket is still wrong after the clean-up. Each of them is optional on its own: an
empty field keeps the value from the ticket. For example, `DATASET_CCCCCCC|891||Correct Name`
keeps the email from ticket 891 and replaces only the name.

A ticket id is required for every row, since the reply goes to that ticket. To submit a
dataset without a ticket, run `submit_dataset.sh` by hand with `-n` and `-m`, see
[Run one dataset](#run-one-dataset).

### 3. Run it

Use an empty working directory, and write the list file there:

```bash
mkdir -p ~/submissions/2026-11-09 && cd ~/submissions/2026-11-09
cat << 'EOF' > list.txt
DATASET_AAAAAAA|889
EOF
/path/to/sda-bpctl/batch-submit/batch_submit.sh --dry-run list.txt   # validate only
/path/to/sda-bpctl/batch-submit/batch_submit.sh list.txt             # submit and reply
```

`--dry-run` only validates each dataset (it reads the uploader from the ticket and runs
the validator with `--dry-run`): nothing is submitted and no reply is sent. It does not
need `TICKET_USER_ID`.

Each dataset gets a subfolder (`./DATASET_AAAAAAA/`) with the full output in
`submit_dataset.log`. At the end, a summary lists what succeeded, failed, was replied to,
or was submitted but not replied to. All files in the subfolders are readable by you only.

### 4. Check the result

| Exit code of a dataset | Meaning | What to do |
|---|---|---|
| 0 | Submitted and replied | nothing |
| 1 | Failed **before** submitting (a check, the validation) | Read `DATASET_X/submit_dataset.log`, fix, run again |
| 3 | **Submitted, but the reply failed** | Do **not** submit again. Reply by hand in the ticket and add the tag. |
| 4 | **Submission started but not confirmed** (no reply sent) | Do **not** submit again. Check the `accession` in the inbox `dataset.xml` and the ingestion job by hand. |

Exit code 4 means the validator did not confirm every step of the production
submission: `dataset_id.txt` is missing, there is no `VALIDATION SUCCESSFUL`, the
ingestion job was not applied, or `sed` reported errors. Its output is kept in
`DATASET_X/submit_production.out`.

`batch_submit.sh` exits 1 if any dataset failed, was not confirmed or any reply failed.

A dataset is never submitted twice: if its folder already has a `dataset_id.txt` (from an
earlier submission, including one that ended with exit code 3 or 4), it is refused with
exit code 1. Use `batch_submit.sh --force list.txt` only if you are sure it must be
submitted again; it then gets a new dataset id.

### 5. Clean up after the ingestion

The dataset folders keep what is needed to resubmit a failed ingestion: `config.yaml`
and the rendered k8s job files (they contain the access token) and the decrypted
metadata (`xml-files/`, `bak/`, `data/xml/`). Once the ingestion is complete, delete them
from the same working directory:

```bash
/path/to/sda-bpctl/batch-submit/cleanup_datasets.sh list.txt
```

It lists what it will delete and asks first (`--yes` to skip the question). Datasets
whose ingestion job is not complete, or cannot be checked with `kubectl`, are skipped
unless you add `--force`. The log, the file list, the info file and `dataset_id.txt` are
kept.

## What happens for each dataset

1. The uploader's email and name are read from the ticket (unless given in the list).
   If the ticket cannot be read, nothing is submitted.
2. The inbox listing is refreshed if it is older than a day (`bpprod-inbox-all.s3.txt` in
   the working directory), and the uploader's folder is found in it. The folder name must
   match exactly, and only one inbox user may have it.
3. The dataset's file list is written.
4. **Dry-run validation.** The dataset is submitted only if the validator reports
   `All checks passed`. Otherwise it stops here and nothing is submitted. With
   `--dry-run` it always stops here.
5. `xml-files` and `xsd-files` are moved to `bak/` and the dataset is submitted to production.
6. A reply is sent to the uploader (the email given in the list, else the ticket's
   customer), the ticket gets the tag
   `validation successful`, and it is assigned to `TICKET_USER_ID`.
7. `<DATASET_FOLDER>.info.env` is written: `export` lines with the dataset id, user,
   uploader and organisation, to `source` in later steps.

The reply is sent only after the submission, and the settings for it are checked
**before** anything is submitted.

## Run one dataset

```bash
mkdir DATASET_AAAAAAA && cd DATASET_AAAAAAA        # the folder name must match -d
/path/to/sda-bpctl/batch-submit/submit_dataset.sh \
    -d DATASET_AAAAAAA -c 889
```

`-n NAME` and `-m EMAIL` replace the name and email from the ticket. Without a ticket,
give `-n` and `-m` instead of `-c`; then no reply is sent. `-v` only validates (dry run)
and `-f` submits a folder that already has a `dataset_id.txt`. The script refuses to run
if the directory name differs from the dataset folder. `submit_dataset.sh -p` only runs the prerequisite checks (add `-t` to
check the ticket settings too).

## Credentials

Created for you when needed:

| What | Source in vault | When |
|---|---|---|
| `~/.sda/s3cmd-bp-master-inbox.conf` (mode 600) | `bp-secrets/S3_keys/STO2/inbox` (keys), `bp-secrets/S3_keys/STO2` (endpoint) | the file is missing |
| `TICKET_API_KEY` | `bp-secrets/bp-tickets`, field `apikey` | the key is not exported. Kept in memory only. |

An existing file is never overwritten. After a key rotation, rebuild it with
`./setup_credentials.sh --force`.

Optional settings: `TICKET_MAILBOX_ID` (default `2`), `TICKET_URL` (default
`https://tickets.nbis.se`), `VAULT_ADDR` (default `https://vault.nbis.se`). An exported
`TICKET_API_KEY` is used instead of the one in vault.

## Troubleshooting

- **An exported `WORKDIR`** is ignored: the validator always works in the dataset folder.
- **`You must log in to https://vault.nbis.se`**: run `vault login` again.
- **`kubectl get ns` failed**: the kubeconfig is expired or the cluster is unreachable
  (VPN?). Create a fresh kubeconfig.
- **`KUBECONFIG file ... not found`** or **`ACCESS_TOKEN is not set`**: see step 1.
- **`TICKET_USER_ID must be set to a number`**: export your agent id (step 1).
- **`could not read the uploader from conversation #N`**: check the ticket number. If the
  ticket's customer has no email, or no name and an email that is not `first.last@...`,
  give them in the list (`DATASET|N|email|name`).
- **`CONVERSATION_ID ... is missing or not a number`**: the row is in the old format
  (`DATASET|email|name|id`). Use `DATASET|id`.
- **`could not read TICKET_API_KEY from vault`**: your vault policy may not allow
  `bp-secrets/bp-tickets`. Export `TICKET_API_KEY` yourself.
- **`expected one inbox user with the folder ..., found 0`**: the folder is not in the
  inbox listing. Delete `bpprod-inbox-all.s3.txt` to get a new listing and check the
  folder name. **`found 2`** (or more): several users have a folder with this name; run
  `submit_dataset.sh` by hand for the right one, or ask the uploader to rename it.
- **`... was already submitted (dataset id ...)`**: the folder has a `dataset_id.txt`.
  Check the ingestion first; use `--force` only to submit it again on purpose.
- **`Current directory ... does not match requested DATASET_FOLDER`**: only when running
  `submit_dataset.sh` by hand: it must be run from inside a folder named like the dataset.
  `batch_submit.sh` creates `./DATASET_FOLDER` and runs it from there for you.

## Re-send the notification mails of fixed datasets

`resend_mails.sh` sends the three ingestion mails again (BigPicture submission, REMS
and the uploader) for datasets that were incomplete when the first mails went out and
have been fixed since. It runs `bpctl mail --resend`, so every subject starts with
`Updated: ` and each mail says that it replaces the earlier one. bpctl must be built
from a version with `mail --resend`.

The list file has one dataset per line: the folder, its accession and the ticket, or the
uploader's email and name when there is no ticket:

```
DATASET_AAAAAAA|aa-Dataset-abc123-def456|889
DATASET_BBBBBBB|aa-Dataset-ghi789-jkl012||jane.doe@example.org|Jane Doe
```

For each dataset it rebuilds what `bpctl mail` needs in `<OUTDIR>/<DATASET_FOLDER>/`, from
the same sources as the original submission:

- `data/<DATASET_FOLDER>-stableIDs.txt`: every file mapped to the dataset (database)
- `data/xml/dataset.txt` and `policy.txt`: `METADATA/dataset.xml` and `policy.xml` from
  the archive, with `retrieve_c4ghfile_using_fileid.sh` from my-sda-tools (`-tools DIR`)
- `data/xml/rems.txt`: `PRIVATE/rems.xml` from the private metadata bucket
- the organisation name from `PRIVATE/organisation.xml`
- `config.yaml` with the dataset and uploader values (no token)

Without `--send` it stops after `bpctl mail --resend --dry-run`, which renders the mails
to `rendered/*.html` and checks the attachments. Read those, then send:

```bash
./resend_mails.sh -l resend.txt -o resend_mails -bpctl ~/bin/bpctl-resend -tools ~/my-sda-tools/scripts
./resend_mails.sh -l resend.txt -o resend_mails -bpctl ~/bin/bpctl-resend -tools ~/my-sda-tools/scripts --send
```

`--send` asks once (type `send`; `-y` skips the question). Each dataset whose three mails
went out gets `sent.ok`, and later runs skip it, so a dataset is never mailed twice. If
sending stops partway, the script prints which mails went out and the
`bpctl mail --recipients ...` command that sends the rest. Copies of all mails are in
the sender's mailbox (BCC).

## Files in this folder

| File | Purpose |
|---|---|
| `batch_submit.sh` | Reads the list file and runs `submit_dataset.sh` for each dataset |
| `submit_dataset.sh` | Checks, validates and submits one dataset, then replies to the ticket |
| `cleanup_datasets.sh` | Deletes the token and decrypted metadata from the dataset folders after the ingestion |
| `setup_credentials.sh` | Creates the missing s3cmd config from vault |
| `get_inbox_filelist.sh` | Writes the S3 listing of the inbox (cached for a day) |
| `get_filelist_for_datasetfolder.sh` | Writes the file list of one dataset folder |
| `send_email_through_bptickets.py` | Sends the reply; also usable alone, see [README_send_email.md](README_send_email.md) |
| `example_email.yaml` | Example config for `send_email_through_bptickets.py` |
| `resend_mails.sh` | Re-sends the ingestion mails of fixed datasets, see [above](#re-send-the-notification-mails-of-fixed-datasets) |
