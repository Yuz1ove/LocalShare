---
name: localshare
description: Operate the LocalShare macOS app and CLI to serve a local folder or expose an existing localhost HTTP service through a temporary trycloudflare.com URL. Use when the user asks to share a local website, preview folder, demo server, webhook receiver, or localhost URL with another person for a short time.
---

# LocalShare

Use the executable inside the installed app:

```bash
localshare_bin=/Applications/LocalShare.app/Contents/MacOS/LocalShare
test -x "$localshare_bin"
"$localshare_bin" --json doctor
```

No account or token is required for a Quick Tunnel. If `doctor` reports that `cloudflared` is missing, reinstall the complete LocalShare app before continuing.

## Share safely

Treat `share` as a live public action. Run it only when the user explicitly asks to expose that exact folder or local service.

Before sharing a folder:

- Resolve the exact path.
- Check that it does not contain secrets, credentials, databases, private documents, or an admin interface.
- Prefer a narrow build/output folder over a repository or home directory.
- Explain that anyone with the URL can access the content while the process runs.

Start the requested share and capture the first JSON object from stdout:

```bash
"$localshare_bin" --json share "/absolute/path/to/public"
"$localshare_bin" --json share "http://127.0.0.1:3000"
```

The success shape is `{"ok":true,"data":{"public_url":"https://…trycloudflare.com"}}`. Keep the process running for as long as the share is needed. Stop it with `Control-C` or `SIGTERM`, then confirm to the user that the URL has expired.

For a local-only preview without a public tunnel:

```bash
"$localshare_bin" --json serve "/absolute/path/to/public"
```

## Rules

- Do not expose a broad directory such as `/`, a home directory, Documents, or an entire repository.
- Do not use Quick Tunnel for production, stable hosting, or sensitive content.
- Expect a different public URL after every restart.
- Do not leave a tunnel running after the requested sharing session.
- Use `--json` when another process needs to parse the result; JSON errors include `error.code` and `error.message` and return a nonzero exit code.
