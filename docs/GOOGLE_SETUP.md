# Connecting Google (Chat + Drive) to Recap

Recap uses your Google account for two things:

- **Google Chat:** list the spaces you're in, and post a thread as you. The thread is the bold title, then the video and the description as replies.
- **Google Drive:** hold videos that are too big to attach to a chat message, and share them with a link.

Recap is a desktop app you run yourself, so it uses a Google Cloud project that **you or your team own**.

**Who does what**
- **One person, once (about 15 minutes):** steps 1–5. You set up the project and put one Client ID into `Config/Google.xcconfig`. There's no secret, since Mac apps use Google's "iOS" client type, which doesn't have one.
- **Everyone else:** open Recap, then **Settings → Accounts → Sign in with Google**. They don't need any IDs, secrets or Cloud console access.

> **You need a Google Workspace account** (a work or school account). The Google Chat API doesn't work with personal @gmail.com accounts.

---

## Checklist

| # | Where | What | Done once per |
|---|---|---|---|
| 1 | Google Cloud console | Create or choose a project | team |
| 2 | APIs & Services → Library | Enable **Google Chat API** and **Google Drive API** | team |
| 3 | Google Auth Platform | Branding, Audience (**Internal**), Data Access (5 scopes) | team |
| 4 | Google Chat API → Configuration | App name, avatar, description; **interactive features off** | team |
| 5 | Google Auth Platform → Clients | Create an **iOS** OAuth client (bundle ID `app.recap.Recap`); paste its Client ID into `Config/Google.xcconfig`; build | team |
| 6 | Recap → Settings → Accounts | **Sign in with Google**. Nothing to paste. | person |
| 7 | Recap → Settings → Sharing | Drive link access, Workspace domain, optional folder | person |

---

## 1. Create or choose a project

1. Go to <https://console.cloud.google.com>.
2. Click the **project picker** at the top left of the page, then **New project**.
3. Name it `Recap`. For **Organization**, pick your company's organization; this matters for step 3. Click **Create**.
4. Make sure the new project is selected in the project picker before continuing. Every step below applies to the selected project.

> If you aren't allowed to create projects, ask your Google Cloud or Workspace admin to create one and give you the **Editor** role on it.

## 2. Turn on the two APIs

Open each link with your project selected, and click **Enable**:

- **Google Chat API:** <https://console.cloud.google.com/apis/library/chat.googleapis.com>
- **Google Drive API:** <https://console.cloud.google.com/apis/library/drive.googleapis.com>

The menu path is **APIs & Services → Library**, then search for each API. It can take a few minutes after enabling before calls succeed.

## 3. Set up the OAuth consent ("Google Auth Platform")

Open **APIs & Services → OAuth consent screen**. In newer consoles this page is called **Google Auth Platform**, with **Branding**, **Audience**, **Data Access** and **Clients** in the left sidebar. If you see **Get started**, click it; it walks through the same fields.

### 3a. Branding
- **App name:** `Recap`
- **User support email:** your email
- **Developer contact information:** your email
- Logo, home page and privacy policy are optional for internal use. Click **Save**.

### 3b. Audience: choose **Internal**
| Choice | When | What it means |
|---|---|---|
| **Internal** (recommended) | The project belongs to your Workspace organization | Anyone in your company can sign in. No Google review, no test-user list, and sign-ins don't expire weekly. |
| External, Testing | The project has no organization, or you need people outside your company | You must add each person under **Test users**. **Their sign-in expires after 7 days**, so they have to click Sign in again each week. |
| External, In production | Public distribution | Google must verify the app before the Chat and Drive permissions work for everyone. |

**Internal** is only offered when the project belongs to a Workspace organization. If you only see **External**, re-create the project under your organization in step 1, or use External + Testing and add yourself as a test user.

### 3c. Data Access: add the scopes
Click **Add or remove scopes**, and add these five. Paste any that aren't in the list into **Manually add scopes**.

| Scope | Why Recap needs it |
|---|---|
| `openid` | Sign-in |
| `https://www.googleapis.com/auth/userinfo.email` (shown as `.../auth/userinfo.email` or "email") | Shows which account is signed in |
| `https://www.googleapis.com/auth/drive.file` | Upload videos and set their sharing. Recap can only see files **it** created, not the rest of your Drive. |
| `https://www.googleapis.com/auth/chat.messages.create` | Post the thread and its replies as you, and attach videos |
| `https://www.googleapis.com/auth/chat.spaces.readonly` | List the spaces you're in |

Click **Update**, then **Save**.

## 4. Configure the Chat app (required for posting)

Google requires a Chat app configuration even though Recap only posts **as you** and never runs as a bot. Without it, listing spaces works but posting fails with **"Google Chat app not found"**.

1. Open <https://console.cloud.google.com/apis/api/chat.googleapis.com/hangouts-chat>. The menu path is **APIs & Services → Enabled APIs & services → Google Chat API → Configuration** tab.
2. Fill in:
   - **App name:** `Recap`
   - **Avatar URL:** any public HTTPS image, for example `https://developers.google.com/chat/images/quickstart-app-avatar.png`
   - **Description:** `Shares screen recordings`
3. Turn **Enable interactive features** **off**. No connection settings or endpoint are needed.
4. Leave **Visibility** empty, and leave the **Logs** setting at its default.
5. Click **Save**. Allow a minute or two for it to take effect.

## 5. Create the OAuth client and build it into Recap

1. Go to **Google Auth Platform → Clients → Create client**, or **APIs & Services → Credentials → Create credentials → OAuth client ID**.
2. **Application type:** **iOS**. Google uses the iOS type for Mac apps too. It has **no client secret**, and sign-in returns to the app through a private link scheme, so no local server is involved.
3. **Name:** `Recap for Mac`
4. **Bundle ID:** `app.recap.Recap`. Leave App Store ID and Team ID empty.
5. Click **Create** and copy the **Client ID**, which ends with `.apps.googleusercontent.com`.
6. In the Recap source folder, open `Config/Google.xcconfig` and set:
   ```
   GOOGLE_OAUTH_CLIENT_ID = 1234567890-abc123.apps.googleusercontent.com
   ```
7. Rebuild: run `./scripts/bootstrap.sh`, then build in Xcode with ⌘R.

The Client ID isn't sensitive. It only identifies the app, and each person still signs in with their own account. It's fine to commit `Config/Google.xcconfig`, so anyone who builds from the repo gets sign-in working with no setup.

**Getting Recap to teammates:** they can build from the repo, or you can send them the built app. In Xcode, use **Product → Archive → Distribute App → Copy App**. Builds signed with a personal team make macOS warn on first open; right-click the app and choose **Open**. For a wider rollout, sign with a Developer ID; see PRD §9.

## 6. Sign in from Recap

1. Open **Recap → Settings… → Accounts → Google (Drive + Chat)** and click **Sign in with Google**.
2. A Google sign-in sheet opens. Choose your work account.
   - With an **External, Testing** app, Google first shows *"Google hasn't verified this app"*. Click **Continue**.
3. On the permissions screen, **leave every box checked** and click **Continue**. Unchecking one leads to "insufficient scopes" errors later.
4. The sheet closes, and Settings shows *"Signed in as you@company.com"*.

Recap stores a refresh token in your macOS **Keychain**; nothing is written to disk in plain text. The MCP server uses the same sign-in. To revoke access later, go to <https://myaccount.google.com/permissions> and remove **Recap**. Then click **Sign out** in Recap.

### Alternative: your own Desktop client (advanced)
If you can't change the build, for example when using someone else's copy of Recap with your own Cloud project:
1. Create a client of type **Desktop app** instead.
2. Paste its Client ID **and** secret into **Settings → Accounts → Advanced: use your own OAuth client**.

Recap then signs in through your browser and a local redirect. Clear both fields to go back to the built-in sign-in.

## 7. Drive sharing settings in Recap

**Settings → Sharing → Google Drive:**

| Setting | Recommended | Notes |
|---|---|---|
| **Link access** | *Anyone in my organization* | Teammates can watch without requesting access. *Anyone with the link* also works if your admin allows public sharing. *Restricted* means only people you share with in Drive. |
| **Workspace domain** | `yourcompany.com` | Required for *Anyone in my organization*. |
| **Folder ID** | optional | Videos go into this folder. Open the folder in Drive; the ID is the last part of the URL: `drive.google.com/drive/folders/`**`1AbC…xyz`**. |

When does Drive get used? With **Auto**, videos up to **200 MB** are attached directly to the Chat message, and bigger ones go to Drive. Change the limit under **Settings → Sharing → Direct upload limits**, or pick **Google Drive link** in the share window for a single share.

## 8. Check that it works

1. Open a recording and click **Share** → **Google Chat**. Your spaces should load; pin your usual ones.
2. Tick one space and click **Share**. In Chat you should see a new thread:
   - **Bold title**: the thread's first message
   - ↳ the video (or a *Watch on Google Drive* link)
   - ↳ the description and chapters

---

## Troubleshooting

| What you see | Cause | Fix |
|---|---|---|
| **Google Chat app not found** (404) | Step 4 not done, or done in a different project | Complete step 4 in the **same** project as the OAuth client; wait 2 minutes |
| **Google Chat API has not been used in project … / SERVICE_DISABLED** (403) | API not enabled | Step 2; wait a few minutes |
| **"This build of Recap has no Google client ID"** | `Config/Google.xcconfig` is empty, or the app wasn't rebuilt after editing it | Do step 5.6–5.7 and rebuild |
| **Error 400: redirect_uri_mismatch** or **invalid_request** with the built-in sign-in | The client isn't the **iOS** type, or its bundle ID isn't `app.recap.Recap` | Create an **iOS** client with that bundle ID (step 5) |
| **Error 400: redirect_uri_mismatch** with your own client | Client type is "Web application" | Use a **Desktop app** client under Advanced |
| **Error 401: invalid_client** | Client ID (or, under Advanced, the secret) mistyped, or the client was deleted | Re-copy from **Clients**; check for spaces at the ends |
| **Error 403: org_internal**, "can only be used within its organization" | The Cloud project is **Internal** and belongs to a different organization than the account signing in | Create the project under the organization of the account you sign in with, i.e. the company whose Chat spaces you post to, and put the new Client ID in `Config/Google.xcconfig`. Or switch **Audience** to **External** and add the account as a test user (see *Using Recap outside the project's organization*). |
| **Error 403: access_denied**, "has not completed the Google verification process" | External + Testing, and you're not a test user | Add yourself under **Audience → Test users**, or switch to **Internal** |
| **Access blocked: admin_policy_enforced** / "has not been granted access" | Your Workspace admin restricts third-party apps | Admin: **Admin console → Security → Access and data control → API controls → Manage third-party app access → Configure new app**, search for the client ID, set **Trusted** |
| Sign-in works, then a week later **invalid_grant / Token has been expired or revoked** | External + Testing tokens expire after 7 days, or access was revoked | Click **Sign in again**; switch the app to **Internal** to stop the weekly expiry |
| **Request had insufficient authentication scopes** (403) | A permission box was unchecked during sign-in, or a scope is missing in step 3c | Add any missing scope, then **Sign in again** with all boxes checked |
| Drive upload works but teammates can't open the link | Link access is *Restricted*, or the domain is wrong | Settings → Sharing → **Anyone in my organization** + correct domain |
| **Sharing outside of the domain is not allowed** | Admin blocks public links | Use **Anyone in my organization** |
| A space is missing from the list | You aren't a member, or it's a DM | Join the space; tick **Show DMs** for direct messages; click ↻ to reload |
| Posting works for you but not a teammate | They haven't signed in, or (External) aren't a test user | They sign in from their own Recap; add them as a test user if External |

### Using Recap outside the project's organization
An **Internal** app only accepts accounts from the organization that owns the Cloud project. There are two ways to use other accounts:

1. **Move the project to your company (recommended).** Sign in to the Cloud console with your company account, check that the project picker shows your company's organization, and repeat steps 1–5 there. Then update `Config/Google.xcconfig` and rebuild. This keeps the Chat app, the consent screen and the Chat spaces in the same Workspace, which is the setup Google Chat supports most simply.
2. **Make the app External.** Go to **Google Auth Platform → Audience → Make external**, keep **Testing**, and under **Test users** add each account, for example `you@othercompany.com`. Limits:
   - Sign-ins expire every 7 days.
   - The other company's admin may have to mark Recap as trusted (see `admin_policy_enforced` above).
   - At most 100 test users.
   - More than that, or no warning screen, needs **Publish app** plus Google's verification of the Chat scopes.
   - Google may not allow posting to another company's Chat spaces from your project's Chat app. If posts fail after sign-in works, use option 1.

### What each piece is, in one line
- **Project:** the container for everything below.
- **APIs:** turn on Chat and Drive for the project.
- **Google Auth Platform:** what users see when signing in, and which permissions (scopes) Recap may ask for.
- **Chat app configuration:** Google's prerequisite for any app that creates Chat messages.
- **OAuth client:** the Client ID built into Recap that starts sign-in. The iOS type has no secret.
- **Sign in:** each person grants Recap access to their own account; tokens stay in their Keychain.
