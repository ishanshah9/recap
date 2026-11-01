# Setting up accounts

Recap needs each connection set up once. All tokens go into the macOS Keychain from **Recap → Settings → Accounts / AI**.

## Anthropic (titles and summaries)

1. Create an API key at <https://platform.claude.com/settings/keys>.
2. Paste it into **Settings → AI → Anthropic API key**.

Without a key, everything else still works: you write titles yourself, or Claude writes them through the MCP server.

## Slack: posts as you

1. Go to <https://api.slack.com/apps> → **Create New App** → **From a manifest**, pick your workspace, and paste:

   ```yaml
   display_information:
     name: Recap
     description: Share screen recordings from Recap
   oauth_config:
     scopes:
       user:
         - chat:write
         - files:write
         - channels:read
         - groups:read
         - im:read
         - mpim:read
         - users:read
   settings:
     org_deploy_enabled: false
     socket_mode_enabled: false
     token_rotation_enabled: false
   ```

2. **Install to Workspace**. Your admin may need to approve it.
3. Copy the **User OAuth Token** (`xoxp-…`) from *OAuth & Permissions* into **Settings → Accounts → Slack** and click **Test**.

Each teammate installs the app for themselves, because each person gets their own user token.

## Google: Drive links and Google Chat

Follow **[GOOGLE_SETUP.md](GOOGLE_SETUP.md)**. It covers the Cloud project, enabling the APIs, OAuth consent (Internal vs External), the five scopes, the Chat app configuration, the Desktop OAuth client, signing in, Drive link settings, and a troubleshooting table.

## Discord

Discord doesn't allow apps to act as your user account, so Recap posts through a channel webhook using your display name and avatar.

1. Go to **Server Settings → Integrations → Webhooks → New Webhook**, choose the channel, and copy the URL.
2. **Settings → Accounts → Discord:** add it with a name such as `#eng-updates`.
3. To post in a thread or forum post in that channel, paste the thread's link into **Reply in a thread** when sharing.

Webhook uploads are capped at 10 MB on most servers. Larger videos go to Drive automatically (auto mode).

## MCP (Claude Desktop / Claude Code)

The app bundle contains the server at `Recap.app/Contents/MacOS/recap-mcp`. **Settings → MCP** shows ready-to-copy config.

**Claude Code:**

```bash
claude mcp add recap -- "/Applications/Recap.app/Contents/MacOS/recap-mcp"
```

**Claude Desktop** (`~/Library/Application Support/Claude/claude_desktop_config.json`):

```json
{
  "mcpServers": {
    "recap": { "command": "/Applications/Recap.app/Contents/MacOS/recap-mcp" }
  }
}
```

The first time the server reads a token, macOS asks whether `recap-mcp` may use the Keychain item. Choose **Always Allow**.

To run the server without the app, for example from CI or another machine, build it with `swift build -c release --product recap-mcp` and pass secrets as environment variables: `RECAP_ANTHROPIC_API_KEY`, `RECAP_SLACK_USER_TOKEN`, `RECAP_GOOGLE_SIGNED_IN_CLIENT_ID` and `RECAP_GOOGLE_REFRESH_TOKEN` (or, for a custom Desktop client, `RECAP_GOOGLE_CLIENT_ID`, `RECAP_GOOGLE_CLIENT_SECRET` and the refresh token) and `RECAP_DISCORD_WEBHOOK_<NAME>`. You can relocate the library with `RECAP_LIBRARY` and the settings file with `RECAP_SETTINGS`.

Example prompts:

- "What did I record today? Give me the transcript of the latest one."
- "Write a title and summary for my latest recording aimed at the design team."
- "Share my latest recording as a reply in https://acme.slack.com/archives/C024BE91L/p1730000000123456"
- "Post recording 3f2a to the #releases Google Chat space, via Drive."
