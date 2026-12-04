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

DevAgents is served at `https://<company>-devagents.<zone>:8080` for each zone (`subjectivetechnologies.com` and `worktwins.com`). `company_setup.sh` publishes those DNS records, then requests one Let's Encrypt certificate covering those names. Until they resolve, `subjective-api-tls.timer` retries the certificate every 15 minutes.

Publish the records by exporting `CLOUDFLARE_API_TOKEN`, or both `CLOUDFLARE_EMAIL` and `CLOUDFLARE_API_KEY`, before the run. The credential is not printed. DevAgents and the older `<company>-api` name are DNS-only, because the browser connects to port 8080 on the machine. CLIProxy is `<company>-cliproxy.<zone>`, proxied, with an origin rule that forwards it to port 8317. A name that already points somewhere else is left untouched and the run stops. With no credential, the run also stops if those names do not already point at this machine. The host firewall is not changed.

The proxy client key is stored in `/etc/subjective-devagents-fastapi.env` (mode 600) and is not printed. The web dashboard reaches CLIProxy through Cloudflare at `https://<company>-cliproxy.<zone>`. CLIProxy listens on all interfaces with `management.allow-remote: true` and the control panel on. `/v1` still needs the client key. The management panel is built from `services/CLIProxyAPI` during setup. It signs in with the Firebase user id, the Firebase token, and the company name. Setup does not download the upstream release, which asks for a management key. Re-running `company_setup.sh` rebuilds that binary when the checkout changed or the installed binary is not our build, puts the network settings back if they drifted, and restarts the proxy only when something changed. The unit gets `FIREBASE_PROJECT_ID` so token checks use the same project as DevAgents. `CLIPROXY_PUBLIC=0` keeps the old localhost-only mode and does not publish the proxied CLIProxy name.

## Company repository folder

The script also creates `/<company>/<company>`, for example `/cardnexia/cardnexia`. The folder name is the company name in lowercase, with anything other than letters, digits and `_` turned into `_`. A space becomes `_`, so `Company Name` is `/company_name/company_name`. A hyphen in the name becomes `_` too. Certificate hostnames stay hyphenated (`company-name-devagents.<zone>`), because a DNS label cannot contain `_` or a space. The company's own repository is cloned there, and the agents write the company's model and code there, for example `/cardnexia/cardnexia/architecture/cardnexia.xmi`. The UML editor opens that file.

The dashboard clones the repository over SSH as root, but the agents run as `subjective`. So the script gives `subjective` read and write access through ACLs, default ACLs included. That covers files created later by root as well. It also adds the folder to the system git `safe.directory` and sets `safe.directory = *` in the git config of `subjective`. The repository itself sits one folder down and every submodule is its own work tree, and before git 2.46 `safe.directory` matches only exact paths, so without the second setting every agent git call fails with "dubious ownership" (DevAgents shows `worktree_observation_failed`). Running the script again fixes the permissions on a repository cloned before this step existed. `company_verify.sh` fails if `subjective` cannot write a file there. It warns if the repository or its `.xmi` model is still missing or empty.

## After the services are up

Each machine has its own CLIProxy. Provider subscriptions stay in that machine's `auths/` directory and are not part of these repositories. A chat turn needs a provider login there. The proxy process starts without one. Antigravity login also needs that company's own Google OAuth client in `ANTIGRAVITY_OAUTH_CLIENT_ID` and `ANTIGRAVITY_OAUTH_CLIENT_SECRET` on the proxy service. Claude, Codex, Grok, and Kimi logins use the provider's public client and then store only that user's subscription locally.

Sign-in is a Firebase ID token for this machine's project. Any account that token verifies for is accepted. The virtual machine is the account boundary, so a new VM does not need an owner email or UID. Set `FIREBASE_PROJECT_ID`, `FIREBASE_AUTH_DOMAIN`, `FIREBASE_API_KEY`, and `FIREBASE_APP_ID` in `/etc/subjective-devagents-fastapi.env`. The API does not assume a project when those are empty.

```bash
sudo -u subjective /subjective/services/CLIProxyAPI/bin/cli-proxy-api \
  --config /subjective/services/CLIProxyAPI/config.yaml --claude-login
```

The same binary accepts `--codex-login`, `--xai-login`, and `--kimi-login`.

For HTTPS, put the certificate at `/etc/subjective-devagents-fastapi/tls/fullchain.pem` and the key at `privkey.pem`, then restart `subjective-devagents-fastapi`. The service listens with TLS when both files are present.

## Chat API callbacks

A channel run reports its progress to the Chat API. `company_setup.sh` writes `COORDINATION_COMPANY_ID`, `COORDINATION_CALLBACK_URL` and `SUBJECTIVE_DEVAGENTS_WORKFLOW_SERVICE_TOKEN` into `/etc/subjective-devagents-fastapi.env`. It takes the company id and service token from `SUBJECTIVE_WORKFLOW_COMPANY` and `SUBJECTIVE_WORKFLOW_SERVICE_TOKEN`, either in its own environment or in the `.env` of the company repository cloned into `/<company>/<company>`. Without them DevAgents reports with the member's Firebase sign-in, and a run that outlives it fails with `invalid_token`. If the repository is cloned after setup, run the script again. `company_verify.sh` warns while any of the three is missing.
