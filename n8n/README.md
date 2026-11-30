# n8n workflows

Code-node logic for the workflows described in the main README. Each file is the
body of one **Code** node; the surrounding nodes are described in its header.

| File | Trigger | Output |
|---|---|---|
| `daily-digest.js` | Schedule, daily | Host and per-container health, warnings only when needed |
| `public-ip-watch.js` | Schedule, hourly | Message only when the WAN address changes |
| `updates-report.js` | Schedule, weekly | Pending package counts, reboot flag |

Every workflow ends in a Discord node. Credentials (Proxmox API token, SSH key,
Discord webhook) live in n8n's credential store and are not part of this repository.

Two things that cost time:

- Workflows only run on their trigger once **published** (formerly "active").
  Saving is not enough.
- `$getWorkflowStaticData` does not persist during manual executions, so
  change-detection workflows appear to never fire while you test them by hand.
