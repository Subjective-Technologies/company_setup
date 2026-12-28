# company_setup

Provision a blank Ubuntu VPS with the DevAgents API and CLIProxy.

Clone this repository on the new server and run `company_setup.sh` as root. The script writes the company name to `/company_name`, creates `/subjective`, clones only the repositories those two services need, and starts them under systemd.

## Requirements

- Ubuntu 22.04, 24.04, or newer
- Root
- No GitHub account on the server. This repository, the DevAgents API, CLIProxy, the chat UI, and the API submodules are public and are cloned over HTTPS.

## Run

```bash
sudo apt-get update
sudo apt-get install -y git
git clone https://github.com/Subjective-Technologies/company_setup.git
cd company_setup
sudo ./company_setup.sh "Company Name"
```

Preview the plan without changing the machine:

```bash
sudo ./company_setup.sh --dry-run "Company Name"
```

Running it again keeps existing checkouts, the generated key, and unit files that already belong to this tree. Both services refuse to start when `/company_name` is missing and no company-name environment variable is set. Re-running setup adds that check to a unit that was installed without it. CLIProxy is compiled from `services/CLIProxyAPI`. A binary that is not that Firebase build is replaced. The upstream CLIProxy release is not downloaded.

Check the install after it finishes. This is read-only and exits 0 only when the files, git checkouts, and both services are healthy:

```bash
sudo ./company_verify.sh "Company Name"
```

Omit the name to accept whatever `/company_name` already contains. A service that is down, a checkout that is missing, or a health check that fails makes the script exit 1. No provider login yet is a warning, not a failure.

## Services

| Unit | Listen |
|---|---|
| `cli-proxy-api.service` | `0.0.0.0:8317` |
| `subjective-devagents-fastapi.service` | `0.0.0.0:8080` |
| `worktwins-ai-agents.service` | no port |

DevAgents is served at `https://<company>-devagents.<zone>:8080` for each zone (`subjectivetechnologies.com` and `worktwins.com`). `company_setup.sh` publishes those DNS records, then requests one Let's Encrypt certificate covering those names. Until they resolve, `subjective-api-tls.timer` retries the certificate every 15 minutes.

Publish the records by exporting `CLOUDFLARE_API_TOKEN`, or both `CLOUDFLARE_EMAIL` and `CLOUDFLARE_API_KEY`, before the run. The credential is not printed. DevAgents and the older `<company>-api` name are DNS-only, because the browser connects to port 8080 on the machine. CLIProxy is `<company>-cliproxy.<zone>`, proxied, with an origin rule that forwards it to port 8317. A name that already points somewhere else is left untouched and the run stops. With no credential, the run also stops if those names do not already point at this machine. The host firewall is not changed.

The proxy client key is stored in `/etc/subjective-devagents-fastapi.env` (mode 600) and is not printed. The web dashboard reaches CLIProxy through Cloudflare at `https://<company>-cliproxy.<zone>`. CLIProxy listens on all interfaces with `management.allow-remote: true` and the control panel on. `/v1` still needs the client key. The CLIProxy binary built from `services/CLIProxyAPI` signs users in with their Firebase user ID, ID token and company name. A successful sign-in opens the dashboard directly. The unit gets `FIREBASE_PROJECT_ID` so token checks use the same project as DevAgents. `CLIPROXY_PUBLIC=0` keeps the old localhost-only mode and does not publish the proxied CLIProxy name.

### CLIProxy panel updates

Setup sets `management.disable-auto-update-panel` to `true` on new and existing installations. CLIProxy can still download the panel on first use when `static/management.html` is missing. The installed panel then stays in place until an operator updates it. Test panel changes with the matching binary because the panel reads the browser session that the binary writes.

For an existing server, update the CLIProxy checkout to a reviewed revision containing the Firebase session fix (`03bd365` or later on main) before re-running setup. Setup keeps the current checkout and rebuilds the binary when the revision changes. After an upgrade, sign in at `/management.html` and reload the dashboard. Neither step should ask for a Management Key.

### DevAgents release

A new DevAgents checkout starts at the `stable` tag, the release whose tests passed in CI, not at the newest commit on main. `DEVAGENTS_REF=<tag or branch>` picks another starting point. If the tag is missing, the checkout stays on main and the run prints a warning. `subjective-devagents-update.timer` then fast-forwards the checkout every 10 minutes as `stable` moves. An existing checkout is never moved by setup.

At the end of the run, setup checks that DevAgents retries refused finish receipts with backoff and moves permanent refusals to a dead-letter table (DevAgents `54eeb7a` or later). It checks that the code is there and that the running service created both tables, `coordination_completion_retries` and `coordination_completions_dead`. Older releases resent a refused receipt every second with no limit. If the checkout is older, the run stops and prints the update command. The update timer is already installed by then. `company_verify.sh` runs the same check and warns when any receipt is in the dead-letter table.

## Company repository folder

The script also creates `/<company>/<company>`, for example `/cardnexia/cardnexia`. The folder name is the company name in lowercase, with anything other than letters, digits and `_` turned into `_`. A space becomes `_`, so `Company Name` is `/company_name/company_name`. A hyphen in the name becomes `_` too. Certificate hostnames stay hyphenated (`company-name-devagents.<zone>`), because a DNS label cannot contain `_` or a space. The company's own repository is cloned there, and the agents write the company's model and code there, for example `/cardnexia/cardnexia/architecture/cardnexia.xmi`. The UML editor opens that file.

The company's code is always at `/<company>/<company>/workspace`. This is usually a symlink to the clone of the company's main repository; for Subjective Technologies, `/subjective_technologies/subjective_technologies/workspace` points to `subjective/`. DevAgents runs every agent there, so each task's own folder (`<repository>/.worktrees/<task>`) branches from the company's repository. A submodule that was never checked out is cloned the first time a task touches it, with the company Key Vault's `GITHUB_TOKEN`. Without `workspace`, agents fall back to `SUBJECTIVE_DEVAGENTS_LLM_WORKSPACE` (`/subjective`), the platform checkout. `company_verify.sh` warns when the link is missing and fails when it is not a git repository.

The dashboard clones the repository over SSH as root, but the agents run as `subjective`. So the script gives `subjective` read and write access through ACLs, default ACLs included. That covers files created later by root as well. It also adds the folder to the system git `safe.directory` and sets `safe.directory = *` in the git config of `subjective`. The repository itself sits one folder down and every submodule is its own work tree, and before git 2.46 `safe.directory` matches only exact paths, so without the second setting every agent git call fails with "dubious ownership" (DevAgents shows `worktree_observation_failed`). Running the script again fixes the permissions on a repository cloned before this step existed. Default ACLs are not enough on their own: a new file's ACL mask comes from the mode its creator asked for, so files that root's git, npm or wrangler create (mode 644 or 755) end up read-only to `subjective`. The script therefore installs `/usr/local/sbin/subjective-company-acl-fix` and `subjective-company-acl.timer`, which every 2 minutes restores write access on any such path (logs: `journalctl -t company-acl`). Git object files stay read-only by design and are skipped. On a server that already runs DevAgents, including one whose `/subjective` is the full monorepo, `company_setup.sh --company-clone-only "Company Name"` sets up only this folder and the timer. `company_verify.sh` fails if `subjective` cannot write a file there or the timer is not running. It warns if the repository or its `.xmi` model is still missing or empty.

## After the services are up

Each machine has its own CLIProxy. Provider subscriptions stay in that machine's `auths/` directory and are not part of these repositories. A chat turn needs a provider login there. The proxy process starts without one. Antigravity login also needs that company's own Google OAuth client in `ANTIGRAVITY_OAUTH_CLIENT_ID` and `ANTIGRAVITY_OAUTH_CLIENT_SECRET` on the proxy service. Claude, Codex, Grok, and Kimi logins use the provider's public client and then store only that user's subscription locally.

Sign-in is a Firebase ID token for this machine's project. Any account that token verifies for is accepted. The virtual machine is the account boundary, so a new VM does not need an owner email or UID. Set `FIREBASE_PROJECT_ID`, `FIREBASE_AUTH_DOMAIN`, `FIREBASE_API_KEY`, and `FIREBASE_APP_ID` in `/etc/subjective-devagents-fastapi.env`. The API does not assume a project when those are empty.

```bash
sudo -u subjective /subjective/services/CLIProxyAPI/bin/cli-proxy-api \
  --config /subjective/services/CLIProxyAPI/config.yaml --claude-login
```

The same binary accepts `--codex-login`, `--xai-login`, and `--kimi-login`.

For HTTPS, put the certificate at `/etc/subjective-devagents-fastapi/tls/fullchain.pem` and the key at `privkey.pem`, then restart `subjective-devagents-fastapi`. The service listens with TLS when both files are present.

## Response times

Every agent turn ends its execution record with a `Timing:` line: wait to start, model calls, tool calls, the rest, and the Chat API journal calls it made. For the whole server, read-only:

```bash
sudo python3 /subjective/services/subjective_devagents_fastapi/scripts/latency_report.py --hours 24
sudo python3 /subjective/services/subjective_devagents_fastapi/scripts/latency_report.py --turn <turn id>
```

It puts each DevAgents turn next to CLIProxy's per-request durations and lists findings: slow model calls and which upstream served them, failed or substituted CLIProxy requests, slow tools, refused dispatch starts with their codes, and turns cut off by a restart.

## Chat API callbacks

A channel run reports its progress to the Chat API. `company_setup.sh` writes `COORDINATION_COMPANY_ID`, `COORDINATION_CALLBACK_URL` and `SUBJECTIVE_DEVAGENTS_WORKFLOW_SERVICE_TOKEN` into `/etc/subjective-devagents-fastapi.env`. It takes the company id and service token from `SUBJECTIVE_WORKFLOW_COMPANY` and `SUBJECTIVE_WORKFLOW_SERVICE_TOKEN`, either in its own environment or in the `.env` of the company repository cloned into `/<company>/<company>`. Without them DevAgents reports with the member's Firebase sign-in, and a run that outlives it fails with `invalid_token`. If the repository is cloned after setup, run the script again. `company_verify.sh` warns while any of the three is missing.

## Key Vault

Each company's Key Vault lives on its own server, inside DevAgents. The dashboard's Key Vault page and the agents' tools (`ListCompanyCredentials`, `PushWithCompanyCredential`) use it. The platform keeps no copy of the secrets.

- **Key.** `company_setup.sh` writes `SUBJECTIVE_KEY_VAULT_KEY` (32 random bytes, hex) into `/etc/subjective-devagents-fastapi.env` once and never prints it. A re-run keeps the existing key. DevAgents takes the key out of its environment at startup and makes its process unreadable to the `subjective` user, the user that agent shells run as.
- **Data.** Secrets are encrypted with AES-256-GCM in `$SUBJECTIVE_CHAT_HOME/key_vault.sqlite3` (mode 600, owned by `subjective`). Set `SUBJECTIVE_KEY_VAULT_DB` to store them elsewhere.
- **Backup.** Back up the env file and the vault file together. Without the key, the secrets cannot be read.
- **Access.** Only the company's active owners and admins can use the vault. DevAgents asks the dashboard (`POST /api/worktwins/companies/<id>/key-vault-access`, authenticated with the workflow service token) whether the user may. No secret is sent in that call.
- **Verify.** `company_verify.sh` checks:
  - that the key is set;
  - that `subjective` cannot read the DevAgents process environment;
  - the mode and owner of the vault file;
  - that `/api/company-key-vault` refuses a request with no sign-in;
  - that the dashboard's owner check answers for this company.

## AI users' WorkFootPrints

`company_setup.sh` also installs `worktwins-ai-agents.service`. It turns the company AI users' DevAgents chats into WorkFootPrints and submits them to the semantizer. The semantizer scores each AI user against every human and against the AI users of its own company only. One service serves every AI user on the machine and runs as root. `AI_AGENTS=0` skips it.

### Layout on a company server

```
/company_name                                    company name
/subjective/services/worktwins_ai_agents/        code: git checkout of worktwins_ai_agents (+ .venv)
  subjective_workfootprint/                        submodule
  plugins/…_datasource/                            submodule
/subjective/data/worktwins_ai_agents/            data (mode 700, owned by subjective), never removed by a re-run
  config.env                                       optional overrides, no secrets
  session/session.json                             live session from DevAgents (mode 600, at most 1 hour)
  hf/                                              pinned MiniLM
  ai_users.json                                    cached AI user list
  ai_<id>/                                         per AI user: atoms, transcripts, WorkFootPrints
/<company>/<company>/workspace                   company workspace, never touched by this service
/root/company_setup/                             these scripts
```

The service keeps code and data apart, so the checkout can become a Docker image and `/subjective/data/<service>` a volume. The only file outside these folders is the systemd unit in `/etc/systemd/system`.

### How it runs

- **Processing runs all the time and needs no sign-in.** Every chat is processed, from the first one, and each chat only once: progress is saved per AI user. Text goes through this machine's CLIProxy, with the client key read from `/etc/subjective-devagents-fastapi.env`. If no provider answers, the service falls back to stories built from the evidence alone. Vectors come from the pinned local MiniLM. Python packages are the exact versions in `requirements.txt`, with CPU-only torch. No local language model is installed.
- **Posting needs a live session.** Each time a member's request to DevAgents passes its check (user id, Firebase token and company name), DevAgents writes that verified token to `session/session.json`. While the token is valid (at most an hour), the service refreshes the AI user list and submits every WorkFootPrint not sent yet. The semantizer checks that the person is a collaborator of the company. The server keeps no long-lived credential. Between sessions, WorkFootPrints wait on the server.
- **First run.** The AI user list comes from the user service during the first live session and is cached after that. Until then, nothing is processed yet, and no chat is lost.
- **Company id.** The service uses `COORDINATION_COMPANY_ID` from the API env, which setup writes when the company repository is cloned. Without it, run setup with `WORKTWINS_COMPANY_ID=company_...`: it writes the id to `config.env`. Without any id, the service is not started.

### Re-runs, restart and checks

- **Re-runs.** Running setup again keeps the checkout and the data. It reinstalls Python packages only when `requirements.txt` changed. It replaces the unit only when the checkout's copy changed, and then restarts the service.
- **Existing servers.** On a server that already runs DevAgents, including one whose `/subjective` is the full monorepo, `company_setup.sh --ai-agents-only "Company Name"` installs or updates only this service. DNS, certificates, DevAgents and CLIProxy are not touched.
- **Restart.** `restart_services.sh` restarts the service last, after CLIProxy and the DevAgents API answer, and checks that it stays up.
- **Verify.** `company_verify.sh` (or `company_verify.sh --ai-agents-only`) checks:
  - the checkout and its submodules, the virtualenv and MiniLM, and that no Qwen model is present
  - both data folders (mode 700, owned by `subjective`)
  - that DevAgents has the session hand-off
  - the company id
  - that the unit is enabled, active and running as root

  It warns while there is no live session, no AI user list or no submission yet.
- **Status.** `/subjective/services/worktwins_ai_agents/.venv/bin/worktwins-ai-agents status -v` shows the live session and each AI user's atoms and pending and submitted WorkFootPrints. Logs: `journalctl -u worktwins-ai-agents`.
