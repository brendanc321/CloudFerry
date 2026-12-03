# Connect CloudFerry to Google Drive

[English](#english) · [中文](#中文)

<a id="english"></a>

There are two ways to connect. Either way your files go to **your own** Google Drive, and only you can see them.

| | Quick start | Your own Google key |
|---|---|---|
| Time | about 1 minute | about 5 minutes, once |
| Cost | free | free |
| Speed | rclone's shared key is used by many apps at once, so Google throttles it, and could switch it off at any time | only you use it, so uploads stay fast and steady |
| Best for | trying CloudFerry, moving a few files | big backups, everyday use, or if you keep seeing rate-limit errors |

You can start with Quick start and switch to your own key later: **Remotes → Use my own key…**.
Your files, backup folders, queue and history stay as they are.

## Quick start

1. In CloudFerry choose **Set Up Google Drive…** (it appears by itself on first launch; it's also in the CloudFerry menu and under **Remotes → Add a cloud**).
2. Choose **Quick start** → **Continue**. Your browser opens Google's sign-in page.
3. Choose your Google account, tick the Google Drive box, then click **Continue**.
4. CloudFerry tests the connection, then shows the account it connected to. Pick the backup folder and you're done.

While you sign in, CloudFerry shows the sign-in link with **Open** and **Copy link**, and how long it has been waiting.

- **Signed in to several Google accounts in your browser?** When Google asks, pick the account whose Drive you want to back up to. If the wrong account is used, click **Copy link** and paste it into a private window, or a browser that's signed in to the right account.
- **Nothing happens?** A **Stuck?** list with the usual causes opens by itself after a minute. **Cancel sign-in** stops the waiting.
- **Google shows an error page?** Some errors only appear in the browser. Pick the error you see from the menu in CloudFerry (**Pick the error you see…**) to get the matching fix, or see [Troubleshooting](#troubleshooting).
- **Connecting a second Google account?** Open **Advanced** on the choose step and give the connection another name.

## Your own Google key

CloudFerry shows this as a checklist (**Use your own Google key**). Each **Open this page** button opens the
right Google Cloud page. After you import the JSON in step 5, the links also open the right project. You can tick each step as you go.

> **Several Google accounts in one browser?** The avatar at the top right of Google Cloud must be the account you
> back up to. Easiest: open the links in a browser window where only that account is signed in.

No Google Cloud project yet? The page in step 1 asks you to create one first. Any name works.

### Step 1: Turn on the Google Drive API

Open <https://console.cloud.google.com/flows/enableapi?apiid=drive.googleapis.com> and click **Enable**.
If it says **Manage**, it's already on.

### Step 2: Set up Google Auth Platform

Open <https://console.cloud.google.com/auth/overview>. Click **Get started**, name it `CloudFerry` and pick your
email, choose **External**, agree, then click **Create**. If you see an overview page instead, it's already done.

### Step 3: Create a Desktop client and download its JSON

Open <https://console.cloud.google.com/auth/clients/create>. Choose **Desktop app** as the application type,
click **Create**, then click **Download JSON** in the dialog. The secret is shown only this once.

> It must be **Desktop app**. A "Web application" key fails with `Error 400: redirect_uri_mismatch`.

### Step 4: Publish the app

Open <https://console.cloud.google.com/auth/audience>, click **Publish app**, then **Confirm**. The status
should read **In production**.

- **Don't leave it in Testing.** In Testing, Google signs CloudFerry out every 7 days, and accounts that aren't
  listed as test users see "Access blocked".
- You don't need Google's verification for personal use (up to 100 users).
- If Google asks for a home page, privacy policy or authorized domain, you can use CloudFerry's public pages
  (the checklist has **Copy** buttons for them):
  - Home page: `https://brendanc321.github.io/cloudferry-site/`
  - Privacy policy: `https://brendanc321.github.io/cloudferry-site/privacy.html`
  - Authorized domain: `brendanc321.github.io`
- You can skip **Data Access**. CloudFerry asks for Google Drive access when you sign in.

### Step 5: Give CloudFerry the JSON you downloaded

Drop the `client_secret_….json` file onto step 5, or click **Choose file…**. If you copied the ID and secret instead, click **Paste from clipboard**.

While the checklist is open, CloudFerry also notices a new `client_secret_….json` in your Downloads folder and
fills in the ID and secret from it. It only opens files with that name. If macOS doesn't let CloudFerry look in
Downloads, the checklist says so and offers **Open Privacy settings**; **Choose file…** always works too.

You can also type the client ID and secret by hand (**Enter the client ID and secret by hand**).
The client ID ends in `.apps.googleusercontent.com`; the secret starts with `GOCSPX-`.

### Step 6: Connect and sign in

Pick the connection (for example `gdrive`) and click **Connect & sign in**. In the browser:

1. Choose your account.
2. **"Google hasn't verified this app"** is expected with your own key: click **Advanced → Go to CloudFerry (unsafe)**.
   It's your own app, under your own account.
3. Tick **See, edit, create and delete all of your Google Drive files**.
4. Click **Continue**.

CloudFerry signs in to a temporary connection first and only replaces the old one after a test passes.
If anything fails, the old connection stays as it was.

Where is my key stored? Only on your Mac, in rclone's config file (`~/.config/rclone/rclone.conf`).
CloudFerry has no server and sends nothing anywhere else.

## Later: signing in again or switching keys

On the **Remotes** page each Google Drive shows the account it's connected to and which key it uses
(**rclone shared key** or **Your own key**).

- **Re-authorize…** (own key) signs in again and keeps your own key. It never quietly falls back to the shared key.
- **Use my own key…** (shared key) opens the checklist above.
- The **…** menu also has **Sign in again…**, plus **Use a different key…** when you're on your own key.

<a id="troubleshooting"></a>

## Troubleshooting

Search this page for the exact words you see. CloudFerry shows the same explanations, with a fix button,
in **Help / About → Troubleshooting**. They're listed in the order people usually hit them.

| What you see | What it means | What to do |
|---|---|---|
| `Error 401: invalid_client` | A brand-new key takes a few minutes to activate, or the ID or secret is wrong. With rclone's shared key, it means Google no longer accepts that key. | Wait about 5 minutes and try again. If it keeps happening, import the downloaded JSON again. On the shared key: switch to your own key. |
| `Error 401: deleted_client` | The key was deleted in Google Cloud (or Google switched off rclone's shared key). | Create a new Desktop app key and import its JSON. |
| `Access blocked: … has not completed the Google verification process` / `Error 403: access_denied` | Your key is still in **Testing**, so only test users may sign in. Also shown when **Cancel** is clicked on Google's page. | On the [Audience page](https://console.cloud.google.com/auth/audience) click **Publish app → Confirm**, then sign in again. If you clicked Cancel, just try again. |
| `Error 400: redirect_uri_mismatch` | The key is a "Web application". | [Create a Desktop app key](https://console.cloud.google.com/auth/clients/create) and import its JSON. |
| `Error 403: org_internal` | The key's Audience is set to **Internal** (one Google Workspace only). | Change it to **External** on the Audience page, or sign in with an account from that Workspace. |
| `Error 400: admin_policy_enforced` / "This app is blocked" | Your company or school Workspace only allows approved apps. | Ask the admin to allow it, or use a personal Google account. |
| "Google hasn't verified this app" | Expected with your own key. | Click **Advanced → Go to CloudFerry (unsafe)**, tick the Google Drive box, then **Continue**. |
| `Insufficient Permission` / `insufficient authentication scopes` | The Google Drive box wasn't ticked during sign-in. | Sign in again and tick **See, edit, create and delete all of your Google Drive files**. |
| `Google Drive API has not been used in project … or it is disabled` (`accessNotConfigured`) | The Drive API is off in your key's project. | [Turn on the Drive API](https://console.cloud.google.com/flows/enableapi?apiid=drive.googleapis.com), wait a minute, then click **Test again**. |
| `invalid_grant: Token has been expired or revoked` | The sign-in expired or was revoked (for example after a Google password change). | **Remotes → Re-authorize…** (or **Sign in again…**). If it happens every 7 days, your key is still in Testing: publish it. |
| `Error 403: Rate Limit Exceeded` | Google is throttling requests. | CloudFerry retries by itself. If you're on the shared key, your own key avoids most of this. |
| `User rate limit exceeded` / upload limit during a big upload | Usually Google's daily upload limit (about 750 GB per account). | Nothing: CloudFerry pauses uploads to that account and continues by itself, usually within 24 hours. Downloads keep working. |
| `listen tcp 127.0.0.1:53682: bind: address already in use` | Another sign-in is still open. | CloudFerry stops its own leftover sign-ins. If it still fails, close any other unfinished rclone sign-in (for example in Terminal) and try again. |
| "Another Google sign-in is still running. Finish or cancel it, then try again." | Only one sign-in can run at a time. | Finish or cancel the other sign-in first. |
| `operation not permitted` | macOS blocked access to the card or folder. | Click **Open Privacy Settings** on the task, or go to System Settings → Privacy & Security → Files and Folders and allow CloudFerry to access **Removable Volumes**. |
| Sign-in page never comes back / "Sign-in timed out" | The browser couldn't reach CloudFerry on `127.0.0.1:53682`, or sign-in wasn't finished within 10 minutes. | Pause VPN, firewall or security apps; click **Copy link** and open it in another browser; try again. **Cancel sign-in** stops the waiting process. |

Still stuck? In CloudFerry open **Help / About**, click **Copy diagnostics**, then **Report a problem** and
paste it into the form. Diagnostics only go to your clipboard; sign-in tokens, secrets, client IDs, emails and your user name are removed.
Please look it over before posting, because issues are public.

---

<a id="中文"></a>

# 中文：把 CloudFerry 连上 Google Drive

两种方式，文件都存在**你自己的** Google Drive 里，只有你能看到。

| | 快速开始 | 你自己的 Google 通道 |
|---|---|---|
| 时间 | 约 1 分钟 | 一次设置，约 5 分钟 |
| 费用 | 免费 | 免费 |
| 速度 | rclone 公用通道被很多软件同时使用，所以会被 Google 限速，也随时可能被停用 | 只有你在用，上传又快又稳 |
| 适合 | 先试用、传少量文件 | 大量备份、日常使用，或者老是遇到限速 |

可以先用「快速开始」，以后再换：**我的网盘 → 用我自己的通道…**。网盘里的文件、备份文件夹、队列和历史记录都不受影响。

## 快速开始

1. 在 CloudFerry 里打开 **设置 Google Drive…**（第一次启动会自动出现；也可以在 CloudFerry 菜单或「我的网盘 → 添加云盘」里打开）。
2. 选 **快速开始** → **继续**，浏览器会打开 Google 登录页。
3. 选择你的 Google 账号，勾选 Google 云端硬盘权限，最后点 **继续**。
4. CloudFerry 会先测试连接，再显示连上的账号。选好备份文件夹就完成了。

登录过程中，CloudFerry 会显示登录链接（带 **打开** 和 **拷贝链接** 按钮）和已经等了多久。

- **浏览器里登录了好几个 Google 账号？** Google 让你选账号时，选你要备份到的那个网盘所属的账号。用错了账号的话，点 **拷贝链接**，粘贴到无痕窗口或登录了正确账号的浏览器里。
- **一直没反应？** 等一分钟，**卡住了？** 会自动展开常见原因。**取消登录** 会停止等待。
- **Google 显示了错误页？** 有些错误只出现在浏览器里。在 CloudFerry 的菜单里选你看到的错误（**选择你看到的错误…**），就会给出对应的修复办法；也可以看下面的 [常见问题排查](#常见问题排查)。
- **要连第二个 Google 账号？** 在选择连接方式那一步展开 **高级**，换一个连接名称。

## 你自己的 Google 通道

CloudFerry 里是一份清单（**用你自己的 Google 通道**），每一步的 **打开这个页面** 都会打开 Google Cloud 里对应的页面；第 5 步导入 JSON 之后，链接还会自动打开对应的项目。做完一步可以打一个勾。

> **一个浏览器里登录了好几个 Google 账号？** Google Cloud 右上角的头像要是你要备份到的那个账号。最省事的办法：在只登录了这个账号的浏览器窗口里打开下面的链接。

还没有 Google Cloud 项目？第 1 步打开的页面会先让你新建一个，名字随意。

### 第 1 步：启用 Google Drive API

打开 <https://console.cloud.google.com/flows/enableapi?apiid=drive.googleapis.com>，点 **启用 Enable**。如果显示 **管理 Manage**，说明已经启用了。

### 第 2 步：设置 Google Auth Platform

打开 <https://console.cloud.google.com/auth/overview>。点 **开始 Get started**，应用名称填 `CloudFerry`、选你的邮箱，受众选 **外部 External**，同意条款后点 **创建 Create**。已经看到概览页面就说明做过了。

### 第 3 步：新建「桌面应用」客户端并下载 JSON

打开 <https://console.cloud.google.com/auth/clients/create>。应用类型选 **桌面应用 Desktop app**，点 **创建 Create**，再在弹窗里点 **下载 JSON Download JSON**。密钥只显示这一次。

> 一定要选 **桌面应用**。「网页应用」类型会报 `Error 400: redirect_uri_mismatch`。

### 第 4 步：发布应用

打开 <https://console.cloud.google.com/auth/audience>，点 **发布应用 Publish app** → **确认 Confirm**，状态应显示 **正式版 In production**。

- **不要停在「测试 Testing」状态。** 测试状态下 Google 每 7 天会把 CloudFerry 登出一次，不在测试用户名单里的账号还会看到 “Access blocked”。
- 个人使用（100 个用户以内）不需要提交 Google 验证。
- 如果 Google 要求填写主页、隐私政策或授权域名，可以用 CloudFerry 的公开页面（清单里有 **拷贝** 按钮）：
  - 主页：`https://brendanc321.github.io/cloudferry-site/`
  - 隐私政策：`https://brendanc321.github.io/cloudferry-site/privacy.html`
  - 授权域名：`brendanc321.github.io`
- **数据访问 Data Access** 页面可以跳过：登录时 CloudFerry 会自己申请 Google Drive 权限。

### 第 5 步：把下载的 JSON 交给 CloudFerry

把 `client_secret_….json` 拖到第 5 步上，或者点 **选择文件…**。如果你拷贝的是 ID 和密钥，点 **从剪贴板粘贴**。

清单开着的时候，CloudFerry 也会发现「下载」文件夹里新出现的 `client_secret_….json`，自动填好 ID 和密钥；它只打开这个名字的文件。如果 macOS 不让 CloudFerry 查看「下载」文件夹，清单里会提示，并提供 **打开隐私设置** 按钮；用 **选择文件…** 也一样可以。

也可以手动填写（**手动填写客户端 ID 和密钥**）：客户端 ID 以 `.apps.googleusercontent.com` 结尾，密钥以 `GOCSPX-` 开头。

### 第 6 步：连接并登录

选好连接（比如 `gdrive`），点 **连接并登录**。在浏览器里：

1. 选择你的账号。
2. 出现 **“Google 尚未验证此应用”** 是正常的：点 **高级 → 转至 CloudFerry（不安全）**。这是你自己账号下的应用。
3. 勾选 **查看、修改、创建和删除您的所有 Google 云端硬盘文件**。
4. 点 **继续**。

CloudFerry 会先登录到一个临时连接，测试通过才替换原来的；任何一步失败，原来的连接都保持不变。

密钥存在哪里？只在你的 Mac 上，rclone 的配置文件里（`~/.config/rclone/rclone.conf`）。CloudFerry 没有服务器，不会把它发到任何地方。

## 以后：重新登录或换通道

「我的网盘」页的每个 Google Drive 都会显示连的是哪个账号、用的是哪种通道（**rclone 公用通道** 或 **你自己的通道**）。

- **重新授权…**（自己的通道）：重新登录一次，继续用你自己的通道，绝不会悄悄换回公用通道。
- **用我自己的通道…**（公用通道）：打开上面的清单。
- **…** 菜单里还有 **重新登录…**；用自己的通道时还有 **换一个通道…**。

## 常见问题排查

在本页搜索你看到的错误原文。CloudFerry 的「帮助 / 关于 → 常见问题排查」里有同样的解释和一键修复按钮。按大家通常遇到的顺序排列。

| 你看到的 | 意思 | 怎么办 |
|---|---|---|
| `Error 401: invalid_client` | 刚创建的通道要几分钟才生效，或者 ID / 密钥抄错了。用 rclone 公用通道时，则是 Google 不再接受它。 | 等大约 5 分钟再试；一直这样就重新导入下载的 JSON。公用通道：换成你自己的通道。 |
| `Error 401: deleted_client` | 通道在 Google Cloud 里被删除了（或 Google 停用了 rclone 公用通道）。 | 新建一个「桌面应用」通道并导入它的 JSON。 |
| `Access blocked: … has not completed the Google verification process` / `Error 403: access_denied` | 通道还在 **测试** 状态，只有测试用户能登录。在 Google 页面上点了「取消」也会这样。 | 在 [Audience 页](https://console.cloud.google.com/auth/audience) 点 **发布应用 → 确认**，再登录一次。只是点了取消的话，直接再试一次。 |
| `Error 400: redirect_uri_mismatch` | 通道类型是「网页应用」。 | [新建桌面应用通道](https://console.cloud.google.com/auth/clients/create) 并导入它的 JSON。 |
| `Error 403: org_internal` | 通道的「目标对象」设成了 **内部 Internal**（只允许某个 Google Workspace）。 | 在 Audience 页改成 **外部 External**，或者用那个 Workspace 里的账号登录。 |
| `Error 400: admin_policy_enforced` / “This app is blocked” | 公司或学校的 Google Workspace 只允许批准过的应用。 | 请管理员放行，或者换个人 Google 账号。 |
| “Google 尚未验证此应用” | 用自己的通道时这是正常的。 | 点 **高级 → 转至 CloudFerry（不安全）**，勾选 Google 云端硬盘权限，再点 **继续**。 |
| `Insufficient Permission` / `insufficient authentication scopes` | 登录时没勾选 Google 云端硬盘权限。 | 重新登录，勾选 **查看、修改、创建和删除您的所有 Google 云端硬盘文件**。 |
| `Google Drive API has not been used in project … or it is disabled`（`accessNotConfigured`） | 通道所在的项目没启用 Drive API。 | [启用 Drive API](https://console.cloud.google.com/flows/enableapi?apiid=drive.googleapis.com)，等一分钟再点 **再测试一次**。 |
| `invalid_grant: Token has been expired or revoked` | 登录过期或被撤销了（比如改了 Google 密码）。 | **我的网盘 → 重新授权…**（或 **重新登录…**）。如果每 7 天就过期一次，说明通道还在测试状态：去发布它。 |
| `Error 403: Rate Limit Exceeded` | Google 在限速。 | CloudFerry 会自动重试。用公用通道的话，换成自己的通道能避开大部分限速。 |
| 大量上传时出现 `User rate limit exceeded` / upload limit | 通常是达到了 Google 每日上传上限（每个账号约 750 GB）。 | 不用管：CloudFerry 会暂停往这个账号上传，之后自动继续，一般在 24 小时内；下载不受影响。 |
| `listen tcp 127.0.0.1:53682: bind: address already in use` | 另一个登录还开着。 | CloudFerry 会自动关掉自己遗留的登录进程；还不行就关掉别的程序（比如终端）里没完成的 rclone 登录，再试一次。 |
| “另一个 Google 登录还在进行。先完成或取消它，再试一次。” | 同一时间只能进行一个登录。 | 先完成或取消另一个登录。 |
| `operation not permitted` | macOS 不让 CloudFerry 读取储存卡或文件夹。 | 点任务上的 **打开隐私设置**，或者到 系统设置 → 隐私与安全性 → 文件和文件夹，允许 CloudFerry 访问 **可移除的宗卷**。 |
| 登录页一直没有回来 / “登录超时了” | 浏览器访问不到本机的 `127.0.0.1:53682`，或者 10 分钟内没完成登录。 | 暂时关掉 VPN、防火墙或安全软件；点 **拷贝链接** 换个浏览器打开；再试一次。**取消登录** 会结束等待中的进程。 |

还是不行？在 CloudFerry 打开 **帮助 / 关于**，点 **拷贝诊断信息**，再点 **报告问题**，粘贴到表单里。诊断信息只在你的剪贴板里；登录令牌、密钥、客户端 ID、邮箱和你的用户名都已去掉。问题页是公开的，发之前请再看一遍。
