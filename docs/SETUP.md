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

1. In <https://console.cloud.google.com>, create a project or pick an existing one.
2. **APIs & Services → Library:** enable the **Google Drive API** and the **Google Chat API**.
3. **Configure the Chat app.** Google requires this even when posting as yourself; without it, sharing fails with "Google Chat app not found".
   1. Open <https://console.cloud.google.com/apis/api/chat.googleapis.com/hangouts-chat> with your project selected at the top. This is **APIs & Services → Google Chat API → Configuration**.
   2. **App name:** `Recap`
   3. **Avatar URL:** any public HTTPS image, for example `https://developers.google.com/chat/images/quickstart-app-avatar.png`
   4. **Description:** `Shares screen recordings`
   5. **Interactive features:** turn **off**. Recap only posts as you, so no endpoint is needed.
   6. Leave **Visibility** empty, and click **Save**. Changes can take a minute or two to apply.
4. **OAuth consent screen:** choose Internal (Workspace) or External in testing mode, then add the scopes `drive.file`, `chat.messages.create`, `chat.spaces.readonly`, `openid` and `email`.
5. **Credentials → Create credentials → OAuth client ID → Desktop app.** Copy the client ID and secret.
6. In Recap: **Settings → Accounts → Google**, paste both, then click **Sign in with Google**. A browser tab opens, and you return to Recap when you're done.
7. **Settings → Sharing:** set your Workspace domain if you want "anyone in my organization" Drive links. Optionally add a Drive folder ID.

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

To run the server without the app, for example from CI or another machine, build it with `swift build -c release --product recap-mcp` and pass secrets as environment variables: `RECAP_ANTHROPIC_API_KEY`, `RECAP_SLACK_USER_TOKEN`, `RECAP_GOOGLE_CLIENT_ID`, `RECAP_GOOGLE_CLIENT_SECRET`, `RECAP_GOOGLE_REFRESH_TOKEN` and `RECAP_DISCORD_WEBHOOK_<NAME>`. You can relocate the library with `RECAP_LIBRARY` and the settings file with `RECAP_SETTINGS`.

Example prompts:

- "What did I record today? Give me the transcript of the latest one."
- "Write a title and summary for my latest recording aimed at the design team."
- "Share my latest recording as a reply in https://acme.slack.com/archives/C024BE91L/p1730000000123456"
- "Post recording 3f2a to the #releases Google Chat space, via Drive."
