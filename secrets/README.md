# secrets/

Files in this directory are git-ignored (except this README and `*.example`).
They are mounted into containers as Docker secrets (`/run/secrets/<name>`).

| File | Used by | How to create |
|------|---------|---------------|
| `slack_webhook_url` | Alertmanager (`api_url_file`) | `cp secrets/slack_webhook_url.example secrets/slack_webhook_url`, then paste your Slack incoming-webhook URL |

With the placeholder URL the stack runs normally; Alertmanager only logs
delivery errors when an alert fires.
